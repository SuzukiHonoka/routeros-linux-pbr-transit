#!/usr/bin/env python3
"""HTTP health endpoint polled by the RouterOS "transit-health" Netwatch entry.

Returns 200 only when this box is configured to forward: forwarding sysctls,
both transit VLANs, policy rules, a default route in tables 100 and 200, and
(optionally) a kernel module. Returns 503 otherwise.

These are configuration checks. They cannot see a firewall rule that drops
forwarded packets or a blocked VLAN, so the router also pings an address that is
only reachable *through* this box ("transit-path4"/"transit-path6" in
routeros/02-pbr-loop-and-netwatch.rsc). Both signals must be healthy.
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import socketserver
import subprocess
import sys

BIND_HOST = os.environ.get("HEALTHZ_HOST", "10.254.10.2")
BIND_PORT = int(os.environ.get("HEALTHZ_PORT", "8099"))
# Seconds a client may stay silent before its connection is closed.
CLIENT_TIMEOUT = float(os.environ.get("HEALTHZ_CLIENT_TIMEOUT", "2"))
# Set to an empty string to skip the module check (transit without nf_preface).
MODULE_ENABLED_PATH = os.environ.get(
    "HEALTHZ_MODULE_ENABLED_PATH",
    "/sys/module/nf_preface/parameters/enabled",
)


def vlan_names():
    """(LAN, WAN) from VLAN_LAN/VLAN_WAN, else from the older HEALTHZ_IFACES=lan,wan."""
    names = [i.strip() for i in os.environ.get("HEALTHZ_IFACES", "").split(",") if i.strip()]
    lan, wan = names if len(names) == 2 else ("eth0.10", "eth0.20")
    return os.environ.get("VLAN_LAN", lan), os.environ.get("VLAN_WAN", wan)


VLAN_LAN, VLAN_WAN = vlan_names()


def file_is(path, accepted):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip() in accepted
    except OSError:
        return False


def ip_lines(*args):
    """Run `ip -N <args>` (numeric tables) and return its output lines."""
    try:
        out = subprocess.run(
            ["ip", "-N", *args],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=1,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return [line.split() for line in out.splitlines()]


def contains(words, *sequence):
    """True if `sequence` appears as consecutive words."""
    size = len(sequence)
    return any(tuple(words[i:i + size]) == sequence for i in range(len(words) - size + 1))


def has_policy_rules(family):
    rules = ip_lines(family, "rule", "show")
    return all(
        any(contains(rule, "iif", iface, "lookup", table) for rule in rules)
        for iface, table in ((VLAN_LAN, "200"), (VLAN_WAN, "100"))
    )


def has_default_route(family, table, iface):
    return any(
        route[:1] == ["default"] and contains(route, "dev", iface) and "linkdown" not in route
        for route in ip_lines(family, "route", "show", "table", table)
    )


def check_health():
    checks = {
        "ip4_fwd": file_is("/proc/sys/net/ipv4/ip_forward", ("1",)),
        "ip6_fwd": file_is("/proc/sys/net/ipv6/conf/all/forwarding", ("1",)),
    }
    for iface in (VLAN_LAN, VLAN_WAN):
        checks[iface] = file_is(f"/sys/class/net/{iface}/operstate", ("up",))
    if MODULE_ENABLED_PATH:
        checks["module"] = file_is(MODULE_ENABLED_PATH, ("1", "Y", "y"))
    for name, family in (("v4", "-4"), ("v6", "-6")):
        checks[f"rules_{name}"] = has_policy_rules(family)
        checks[f"route_out_{name}"] = has_default_route(family, "200", VLAN_WAN)
        checks[f"route_in_{name}"] = has_default_route(family, "100", VLAN_LAN)
    return all(checks.values()), checks


class Handler(BaseHTTPRequestHandler):
    timeout = CLIENT_TIMEOUT

    def do_GET(self):
        ok, checks = check_health()
        body = (f"ok={ok} " + " ".join(f"{k}={v}" for k, v in checks.items()) + "\n").encode()
        self.send_response(200 if ok else 503)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):  # pylint: disable=redefined-builtin
        pass


class Server(ThreadingHTTPServer):
    """One thread per client, so an idle connection cannot delay a probe."""

    daemon_threads = True
    request_queue_size = 128

    def server_bind(self):
        # HTTPServer would look up this host's name in DNS here, before it listens.
        # With DNS down (e.g. at boot) that refuses probes until the lookup times out.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    def handle_error(self, request, client_address):
        # A probe that hangs up early is normal; anything else is a real bug.
        if not isinstance(sys.exc_info()[1], (ConnectionError, TimeoutError)):
            super().handle_error(request, client_address)


if __name__ == "__main__":
    Server((BIND_HOST, BIND_PORT), Handler).serve_forever()
