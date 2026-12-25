# 5-Layer Remote Failsafe Policy & Rollback Runbook

When deploying an inline transit box remotely, a misconfiguration or hardware hang on the Linux box must **never** sever remote administrative access or leave LAN devices offline.

---

## Five-Layer Defense in Depth

### Layer 1 — Permanent Out-of-Band Management Exemptions
The following traffic **never** enters the transit loop (stays in RouterOS `main` with FastTrack):
- Any packet destined to RouterOS itself (`dst-address-type=local`)
- All non-TCP traffic (keeps WireGuard, Tailscale, DNS UDP 53, DHCP, ICMP directly on RouterOS)
- Linux transit host's own MAC address (`src-mac-address=<LINUX_TRANSIT_MAC>`) so it never loops back to itself
- Optional dedicated management ports on internal servers (e.g., SSH / VPN TLS ports via `src-port=`)
- Private/infrastructure subnets (LAN-to-LAN, ONT/modem management, switch management, VPN subnets, transit `/30` subnets)
- DNS (`dst-port=53`) so RouterOS `dst-nat` DNS redirects keep working

### Layer 2 — RouterOS Safe Mode + Scheduled Dead-Man's Switch
- Enable **Safe Mode (`Ctrl+X` in CLI / Safe Mode button in Winbox)** during all interactive firewall/routing edits.
- Before widening the PBR loop to the whole LAN, arm `routeros/03-deadman-switch.rsc`, which automatically disables the monitor, its probes and all `transit-loop` rules after 10 minutes unless cancelled.

### Layer 3 — Automated Fail-Open by the Router
Three Netwatch probes run every 2 seconds. All must be up for the loop to run:

| Probe | What it proves |
|---|---|
| `transit-health` | The Linux box reports a correct configuration: forwarding on, both VLANs up, policy rules and default routes present in tables 100 and 200 (IPv4 and IPv6), and the optional kernel module enabled |
| `transit-path4`, `transit-path6` | A packet is really forwarded through the box in both directions. This catches a firewall drop or a blocked VLAN, which no configuration check can see |

**How the path probe works.** The router pings `10.254.30.1` / `fd10:beef:30::1`. Its only route there is through the Linux box, which forwards the ping from `eth0.10` to `eth0.20`, back to the router, where `dst-nat` answers it. Linux rewrites the source of this probe only, so on its second pass the router sees a new connection instead of matching its own first one. The probe never leaves the router, so an ISP outage does not trigger fail-open.

The `transit-monitor` scheduler reads the probes every 3 seconds. It runs on the router, so it also works when the Linux box is completely dead.

- **3 bad readings in a row** (9-12 s measured on CHR): disables all `transit-loop` rules. New connections use direct FastTrack routing, and open ones pause during detection and then continue directly.
- **5 good readings in a row** (~15s): enables `raw` rules, waits 1 second because RouterOS applies the two tables separately, then enables `mangle` rules.
- One lost probe changes nothing.

To keep the loop off, disable the `transit-monitor` scheduler. It re-enables any `transit-loop` rule that it finds disabled while the box is healthy.

### Layer 4 — Linux Hardware Watchdog
`/etc/systemd/system.conf.d/watchdog.conf` sets `RuntimeWatchdogSec=30s`. If the Linux kernel hangs, the hardware watchdog automatically reboots the SBC while Layer 3 keeps the LAN online in fail-open mode.

### Layer 5 — Canary Testing + Live Failsafe Drill
Always test on a single non-critical IP (or a temporary secondary IP on a test host) and intentionally stop `pbr-transit-healthz.service` / reboot the Linux box to verify both fail-open and auto-recovery before cutting over the full LAN.

---

## Emergency Rollback Commands

### 1. Instant Bypass on RouterOS (< 2 Seconds)
```rsc
/system/scheduler/disable [find name="transit-monitor"]
/tool/netwatch/disable [find name~"^transit-(health|path4|path6)\$"]
/ip/firewall/mangle/disable [find comment~"transit-loop"]
/ipv6/firewall/raw/disable [find comment~"transit-loop"]
:delay 1s
/ipv6/firewall/mangle/disable [find comment~"transit-loop"]
/ip/firewall/raw/disable [find comment~"transit-loop"]
```
Do not remove the `transit-conn` connections: open connections keep their NAT entry and continue directly. Removing the entries cuts every download in progress.

To turn the loop back on:
```rsc
/tool/netwatch/enable [find name~"^transit-(health|path4|path6)\$"]
/system/scheduler/enable [find name="transit-monitor"]
```

### 2. Full RouterOS Binary Backup Restore
```rsc
/system/backup/load name=pre-transit.backup
```

### 3. Clean Removal on the Linux Transit Box
Bypass the loop on the router first (section 1). Then, from a checkout of this repo:
```bash
sudo linux-transit/scripts/uninstall.sh
sudo cp -a /etc/netplan/01-transit-vlans.yaml.bak /etc/netplan/01-transit-vlans.yaml 2>/dev/null || sudo rm -f /etc/netplan/01-transit-vlans.yaml
sudo netplan generate
sudo reboot
```
The reboot clears values that only live in the kernel: IRQ affinity, RPS, offloads, coalescing and sysctls. If you disabled `irqbalance`, re-enable it with `sudo systemctl enable --now irqbalance`.

---

## Upgrading from a Version Without `transit-monitor`

The old rules and the old `transit-health` Netwatch entry must go before the new files are imported. LAN traffic uses direct routing in the meantime.

1. Linux box: install the new files as in README Phase 1 and restart the three services. The old router configuration keeps working with them.
2. Router, in Safe Mode, after a backup: run the bypass from section 1, then remove the old entries:
```rsc
/tool/netwatch/remove [find name="transit-health"]
/ip/firewall/mangle/remove [find comment~"^transit-"]
/ip/firewall/raw/remove [find comment~"^transit-"]
/ipv6/firewall/mangle/remove [find comment~"^transit-"]
/ipv6/firewall/raw/remove [find comment~"^transit-"]
/ipv6/firewall/filter/remove [find comment~"^transit-"]
/ip/firewall/address-list/remove [find list~"^transit_"]
/ipv6/firewall/address-list/remove [find list~"^transit_"]
```
3. Import sections 4-7 of `routeros/01` (the VLANs, addresses, tables and routes already exist), then `routeros/02` with your placeholders and a canary client, and continue with README Phase 3.
