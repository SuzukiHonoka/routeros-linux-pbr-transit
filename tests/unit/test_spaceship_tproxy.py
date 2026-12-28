"""Tests for spaceship-tproxy/scripts/spaceship-tproxy.sh with stubbed system tools."""

import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "spaceship-tproxy/scripts/spaceship-tproxy.sh"
STUBS = {
    # "nft -f -" stores the ruleset and marks the table as loaded
    "nft": 'case "$1" in -f) cat > "$ROOT/ruleset" ;; list) [ -e "$ROOT/ruleset" ] ;; delete) rm "$ROOT/ruleset" ;; esac',
    "ss": "echo LISTEN",
    "curl": 'exit "${HEALTH:-0}"',
    # No rule exists: the script deletes until iptables reports an error
    **dict.fromkeys(("iptables", "ip6tables"), 'case "$*" in *" -C "* | *" -D "*) exit 1 ;; esac'),
}
QUIET = ("ip", "flock", "systemctl")


class SpaceshipTproxy(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)
        (self.root / "bin").mkdir()
        for name, body in {**STUBS, **dict.fromkeys(QUIET, "exit 0")}.items():
            stub = self.root / "bin" / name
            stub.write_text(f"#!/bin/sh\n{body}\n")
            stub.chmod(0o755)
        self.ruleset = self.root / "ruleset"
        self.flag = self.root / "disabled"

    def run_script(self, action, config="", code=0, **env):
        (self.root / "config").write_text(config)
        result = subprocess.run(
            ["bash", str(SCRIPT), action], check=False, capture_output=True, text=True, timeout=20,
            env={"PATH": f"{self.root}/bin:{os.environ['PATH']}", "ROOT": str(self.root),
                 "CONFIG": f"{self.root}/config", "FLAG": str(self.flag), "LOCK": f"{self.root}/lock",
                 "DNSMASQ_FILE": f"{self.root}/dnsmasq.conf", **env})
        self.assertEqual(result.returncode, code, result.stderr)
        return result.stderr

    def test_exclusions_come_before_every_accept_and_client_rule(self):
        self.run_script("add", 'CLIENTS_V4="192.0.2.0/24"\nCLIENTS_V6="2000::/3"\n'
                               'EXCLUDE_V4="192.0.2.5, 192.0.2.6"\nEXCLUDE_V6_HOSTS="::1:2:3:4,::5:6:7:8"\n')
        rules = self.ruleset.read_text()
        chain = rules[rules.index("chain prerouting"):]
        first_accept = chain.index("accept\n", chain.index("policy accept") + len("policy accept;"))
        for rule in ("ip saddr { 192.0.2.5, 192.0.2.6 } return",
                     "ip6 saddr & ::ffff:ffff:ffff:ffff == ::1:2:3:4 return",
                     "ip6 saddr & ::ffff:ffff:ffff:ffff == ::5:6:7:8 return"):
            self.assertLess(chain.index(rule), first_accept)
            self.assertLess(chain.index(rule), chain.index("@clients_v4"))

    def test_no_clients_gives_empty_sets(self):
        self.run_script("add")
        rules = self.ruleset.read_text()
        for family in ("v4", "v6"):
            line = next(x for x in rules.splitlines() if f"set clients_{family} " in x)
            self.assertNotIn("elements", line)
        self.assertNotIn("udp sport", rules)

    def test_port_settings(self):
        self.run_script("add", 'PORTS="80, 443"\nBYPASS_UDP_SPORTS="51820"\n')
        rules = self.ruleset.read_text()
        self.assertIn("th dport != { 80, 443 } return", rules)
        self.assertIn("udp sport { 51820 } return", rules)

    def test_disable_holds_until_enable(self):
        self.run_script("add")
        self.run_script("disable")
        self.assertFalse(self.ruleset.exists())
        self.assertIn("nothing added", self.run_script("add"))
        self.assertFalse(self.ruleset.exists())
        self.run_script("enable")
        self.assertTrue(self.ruleset.exists())

    def test_nothing_is_loaded_while_spaceship_is_not_ready(self):
        self.assertIn("not ready", self.run_script("add", code=1, HEALTH="7"))
        self.assertFalse(self.ruleset.exists())


if __name__ == "__main__":
    unittest.main()
