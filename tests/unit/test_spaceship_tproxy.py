"""Tests for spaceship-tproxy/scripts/spaceship-tproxy.sh with stubbed system tools."""

import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "spaceship-tproxy/scripts/spaceship-tproxy.sh"
STUBS = {
    # "nft -f -" stores the ruleset and marks the table as loaded
    "nft": 'case "$1" in -f) cat > "$ROOT/ruleset" ;; list) [ -e "$ROOT/ruleset" ] ;; delete) [ -z "${STUCK:-}" ] && rm "$ROOT/ruleset" ;; esac',
    "ss": "echo LISTEN",
    "curl": 'exit "${HEALTH:-0}"',
    # No rule exists: the script deletes until iptables reports an error
    **{name: f'case "$*" in *" -C "* | *" -D "*) exit 1 ;; esac; echo "{name} $*" >> "$ROOT/firewall"'
       for name in ("iptables", "ip6tables")},
    # Like spaceship-dnsmasq-apply.sh: a file that does not change causes no restart
    "dnsmasq-apply": 'if [ "$1" = --delete ]; then rm -f "$2"; echo delete >> "$ROOT/restarts"\n'
                     'elif ! cmp -s "$1" "$2"; then cp "$1" "$2"; sed -n "1s/.*(\\(.*\\)).*/\\1/p" "$2" >> "$ROOT/restarts"; fi',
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
                 "DNSMASQ_FILE": f"{self.root}/dnsmasq.conf",
                 "DNSMASQ_APPLY": f"{self.root}/bin/dnsmasq-apply", **env})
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

    def restarts(self):
        path = self.root / "restarts"
        return path.read_text().split() if path.exists() else []

    def test_disable_restarts_dnsmasq_once_and_keeps_an_upstream(self):
        config = "MANAGE_DNSMASQ=yes\n"
        self.run_script("add", config)
        self.run_script("disable", config)
        self.assertEqual(self.restarts(), ["spaceship", "fallback"])
        self.assertIn("server=223.5.5.5", (self.root / "dnsmasq.conf").read_text())
        self.run_script("remove", config)
        self.assertEqual(self.restarts(), ["spaceship", "fallback"])

    def test_dns_falls_back_even_if_the_rules_cannot_be_deleted(self):
        config = "MANAGE_DNSMASQ=yes\n"
        for action in ("remove", "disable"):
            self.run_script("enable", config)
            self.assertIn("still loaded", self.run_script(action, config, code=1, STUCK="1"))
            self.assertEqual(self.restarts()[-1], "fallback")

    def test_dnsmasq_is_left_alone_by_default(self):
        for action in ("add", "remove", "disable", "enable"):
            self.run_script(action)
        self.assertEqual(self.restarts(), [])

    def test_dns_ports_open_for_both_families_without_spaceship(self):
        self.run_script("dns-ports", 'DNSMASQ_CLIENTS_V4="192.0.2.0/24"\nDNSMASQ_CLIENTS_V6="2001:db8::/64"\n', HEALTH="7")
        rules = (self.root / "firewall").read_text()
        for command, source in (("iptables", "192.0.2.0/24"), ("ip6tables", "2001:db8::/64")):
            for proto in ("udp", "tcp"):
                self.assertIn(f"{command} -w -t filter -I INPUT 1 -i eth0 -s {source} -p {proto} --dport 53", rules)
        self.assertFalse(self.ruleset.exists())

    def test_warns_about_a_range_without_exclusions(self):
        wide = 'CLIENTS_V4="192.0.2.0/24"\nCLIENTS_V6="2000::/3"\n'
        log = self.run_script("add", wide + 'EXCLUDE_V4="192.0.2.5"\n')
        self.assertNotIn("CLIENTS_V4 covers", log)
        self.assertIn("CLIENTS_V6 covers a range but EXCLUDE_V6_HOSTS is empty", log)
        self.assertNotIn("WARNING", self.run_script("add", wide + 'EXCLUDE_V4="192.0.2.5"\nEXCLUDE_V6_HOSTS="::1:2:3:4"\n'))
        self.assertNotIn("WARNING", self.run_script("add", 'CLIENTS_V4="192.0.2.9/32, 192.0.2.8"\nCLIENTS_V6="2001:db8::9/128"\n'))


if __name__ == "__main__":
    unittest.main()
