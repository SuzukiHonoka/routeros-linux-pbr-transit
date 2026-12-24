"""Unit tests for linux-transit/scripts/healthz.py (standard library only)."""

import contextlib
import importlib.util
import io
import os
import pathlib
import socket
import struct
import threading
import time
import unittest
from unittest import mock
import urllib.error
import urllib.request

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "linux-transit/scripts/healthz.py"
spec = importlib.util.spec_from_file_location("healthz", SCRIPT)
healthz = importlib.util.module_from_spec(spec)
spec.loader.exec_module(healthz)

GOOD = {
    ("rule", "show"): "0: from all lookup 255\n"
                      "100: from all iif eth0.10 lookup 200 proto static\n"
                      "100: from all iif eth0.20 lookup 100 proto static\n",
    ("route", "show", "table", "200"): "default via 10.254.20.1 dev eth0.20 proto static\n",
    ("route", "show", "table", "100"): "default via 10.254.10.1 dev eth0.10 proto static\n",
}


def fake_ip(outputs, broken_family=None, override=None):
    def run(family, *args):
        text = outputs[args]
        if family == broken_family:
            text = override.get(args, text)
        return [line.split() for line in text.splitlines()]
    return run


class CheckHealth(unittest.TestCase):
    def check(self, broken_family=None, override=None, bad_file=None):
        with mock.patch.object(healthz, "ip_lines", fake_ip(GOOD, broken_family, override or {})), \
             mock.patch.object(healthz, "file_is", lambda path, _: bad_file is None or bad_file not in path):
            return healthz.check_health()

    def test_all_good(self):
        ok, checks = self.check()
        self.assertTrue(ok, checks)

    def test_missing_default_route_in_either_table_and_family(self):
        for family, suffix in (("-4", "v4"), ("-6", "v6")):
            for table, name in (("200", "route_out"), ("100", "route_in")):
                with self.subTest(family=family, table=table):
                    override = {("route", "show", "table", table): "10.254.20.0/30 dev eth0.20\n"}
                    ok, checks = self.check(family, override)
                    self.assertFalse(ok)
                    self.assertEqual([k for k, v in checks.items() if not v], [f"{name}_{suffix}"])

    def test_default_route_on_wrong_or_dead_interface(self):
        for route in ("default via 192.168.88.1 dev eth0\n",
                      "default via 10.254.20.1 dev eth0.20 dead linkdown\n"):
            with self.subTest(route=route):
                self.assertFalse(self.check("-4", {("route", "show", "table", "200"): route})[0])

    def test_missing_rule(self):
        for family in ("-4", "-6"):
            with self.subTest(family=family):
                override = {("rule", "show"): "100: from all iif eth0.10 lookup 200\n"}
                self.assertFalse(self.check(family, override)[0])

    def test_similar_names_do_not_match(self):
        override = {("rule", "show"): "100: from all iif eth0.100 lookup 200\n"
                                      "100: from all iif eth0.20 lookup 1000\n"}
        self.assertFalse(self.check("-4", override)[0])

    def test_file_checks(self):
        for path in ("ip_forward", "ipv6/conf/all/forwarding", "eth0.10", "eth0.20", "nf_preface"):
            with self.subTest(path=path):
                self.assertFalse(self.check(bad_file=path)[0])

    def test_module_check_can_be_disabled(self):
        with mock.patch.object(healthz, "MODULE_ENABLED_PATH", ""):
            self.assertTrue(self.check(bad_file="nf_preface")[0])

    def test_ip_command_failure_is_unhealthy(self):
        with mock.patch.object(healthz.subprocess, "run", side_effect=OSError):
            self.assertEqual(healthz.ip_lines("-4", "rule", "show"), [])


class InterfaceNames(unittest.TestCase):
    def test_old_and_new_variables(self):
        for env, expected in (({}, ("eth0.10", "eth0.20")),
                              ({"HEALTHZ_IFACES": "end0.10, end0.20"}, ("end0.10", "end0.20")),
                              ({"HEALTHZ_IFACES": "end0.10,end0.20", "VLAN_LAN": "a", "VLAN_WAN": "b"}, ("a", "b"))):
            with self.subTest(env=env), mock.patch.dict(os.environ, env, clear=True):
                self.assertEqual(healthz.vlan_names(), expected)


class HttpServer(unittest.TestCase):
    healthy = True

    def setUp(self):
        patcher = mock.patch.object(healthz, "check_health", lambda: (self.healthy, {"x": self.healthy}))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.server = healthz.Server(("127.0.0.1", 0), healthz.Handler)
        self.address = self.server.server_address
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def get(self):
        url = f"http://{self.address[0]}:{self.address[1]}/healthz"
        try:
            with urllib.request.urlopen(url, timeout=2) as response:
                return response.status
        except urllib.error.HTTPError as error:
            with error:
                return error.code

    def test_status_codes(self):
        self.assertEqual(self.get(), 200)
        self.healthy = False
        self.assertEqual(self.get(), 503)

    def test_twenty_idle_clients_do_not_delay_a_probe(self):
        idle = [socket.create_connection(self.address) for _ in range(20)]
        try:
            started = time.monotonic()
            self.assertEqual(self.get(), 200)
            self.assertLess(time.monotonic() - started, 1)
            idle[0].settimeout(healthz.CLIENT_TIMEOUT + 2)
            self.assertEqual(idle[0].recv(1), b"", "idle client was not disconnected")
        finally:
            for conn in idle:
                conn.close()

    def test_startup_does_not_wait_for_dns(self):
        with mock.patch.object(socket, "getfqdn", side_effect=AssertionError("DNS lookup")):
            healthz.Server(("127.0.0.1", 0), healthz.Handler).server_close()

    def test_early_disconnect_leaves_no_traceback(self):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            for payload in (b"", b"GET /healthz HTTP/1.0\r\n\r\n"):
                conn = socket.create_connection(self.address)
                conn.sendall(payload)
                # Zero linger: close() sends RST instead of FIN.
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                conn.close()
            time.sleep(0.3)
            self.assertEqual(self.get(), 200)
        self.assertEqual(stderr.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
