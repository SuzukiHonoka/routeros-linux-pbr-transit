#!/usr/bin/env python3
"""Lightweight HTTP health endpoint for RouterOS Netwatch fail-open monitoring.

Returns HTTP 200 OK only when IPv4/IPv6 forwarding, both transit VLAN interfaces,
and (optionally) a target kernel module's enabled parameter are all healthy.
Otherwise returns HTTP 503 so RouterOS Netwatch fails open to direct routing.
"""

from http.server import BaseHTTPRequestHandler, HTTPServer
import os
import subprocess

BIND_HOST = os.environ.get("HEALTHZ_HOST", "10.254.10.2")
BIND_PORT = int(os.environ.get("HEALTHZ_PORT", "8099"))
TRANSIT_IFACES = [i.strip() for i in os.environ.get("HEALTHZ_IFACES", "eth0.10,eth0.20").split(",") if i.strip()]
VLAN_LAN = os.environ.get("VLAN_LAN", TRANSIT_IFACES[0] if len(TRANSIT_IFACES) > 0 else "eth0.10")
VLAN_WAN = os.environ.get("VLAN_WAN", TRANSIT_IFACES[1] if len(TRANSIT_IFACES) > 1 else "eth0.20")
# Set to empty string to skip kernel module check (e.g. generic L3 transit without nf_preface)
MODULE_ENABLED_PATH = os.environ.get(
    "HEALTHZ_MODULE_ENABLED_PATH",
    "/sys/module/nf_preface/parameters/enabled",
)


def read_stripped(path: str) -> str:
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read().strip()


def has_policy_rules(family_flag: str) -> bool:
    try:
        out = subprocess.check_output(
            ["ip", "-N", family_flag, "rule", "show"],
            text=True,
            timeout=1,
        )
        return (
            f"iif {VLAN_LAN} lookup 200" in out
            and f"iif {VLAN_WAN} lookup 100" in out
        )
    except Exception:
        return False


def check_health():
    checks = {}
    try:
        checks["ip4_fwd"] = read_stripped("/proc/sys/net/ipv4/ip_forward") == "1"
    except OSError:
        checks["ip4_fwd"] = False

    try:
        checks["ip6_fwd"] = read_stripped("/proc/sys/net/ipv6/conf/all/forwarding") == "1"
    except OSError:
        checks["ip6_fwd"] = False

    for iface in TRANSIT_IFACES:
        try:
            checks[iface] = read_stripped(f"/sys/class/net/{iface}/operstate") == "up"
        except OSError:
            checks[iface] = False

    if MODULE_ENABLED_PATH:
        try:
            checks["module"] = read_stripped(MODULE_ENABLED_PATH) in ("1", "Y", "y")
        except OSError:
            checks["module"] = False

    checks["rules_v4"] = has_policy_rules("-4")
    checks["rules_v6"] = has_policy_rules("-6")

    return all(checks.values()), checks


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        ok, checks = check_health()
        body = (f"ok={ok} " + " ".join(f"{k}={v}" for k, v in checks.items()) + "\n").encode()
        self.send_response(200 if ok else 503)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    HTTPServer((BIND_HOST, BIND_PORT), Handler).serve_forever()
