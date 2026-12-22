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
- Before widening the PBR loop to the whole LAN, arm `routeros/03-deadman-switch.rsc`, which automatically disables Netwatch and all `transit-loop` rules after 10 minutes unless cancelled.

### Layer 3 — Automated Fail-Open via RouterOS Netwatch
RouterOS `/tool/netwatch` probes `http://10.254.10.2:8099/healthz` every 5 seconds (`timeout=2s`). The Linux health daemon only returns HTTP `200 OK` when:
1. `net.ipv4.ip_forward == 1`
2. `net.ipv6.conf.all.forwarding == 1`
3. Both `eth0.10` and `eth0.20` report `operstate == up`
4. *(Optional)* Target kernel module reports `enabled == 1/Y`

- **On-Down (~10–15s):** Disables all `transit-loop` IPv4/IPv6 `mangle` and `raw` rules, clears `connection-mark=transit-conn` entries so in-flight sessions fail over immediately, and logs a warning. All LAN traffic seamlessly falls back to direct RouterOS FastTrack routing.
- **On-Up:** Re-enables `raw` rules first (preventing conntrack collision), then `mangle` rules, restoring inline transit automatically.

### Layer 4 — Linux Hardware Watchdog
`/etc/systemd/system.conf.d/watchdog.conf` sets `RuntimeWatchdogSec=30s`. If the Linux kernel hangs, the hardware watchdog automatically reboots the SBC while Layer 3 keeps the LAN online in fail-open mode.

### Layer 5 — Canary Testing + Live Failsafe Drill
Always test on a single non-critical IP (or a temporary secondary IP on a test host) and intentionally stop `pbr-transit-healthz.service` / reboot the Linux box to verify both fail-open and auto-recovery before cutting over the full LAN.

---

## Emergency Rollback Commands

### 1. Instant Bypass on RouterOS (< 2 Seconds)
```rsc
/tool/netwatch/disable [find name="transit-health"]
/ip/firewall/mangle/disable [find comment~"transit-loop"]
/ip/firewall/raw/disable [find comment~"transit-loop"]
/ipv6/firewall/mangle/disable [find comment~"transit-loop"]
/ipv6/firewall/raw/disable [find comment~"transit-loop"]
/ip/firewall/connection/remove [find connection-mark=transit-conn]
/ipv6/firewall/connection/remove [find connection-mark=transit-conn]
```

### 2. Full RouterOS Binary Backup Restore
```rsc
/system/backup/load name=pre-transit.backup
```

### 3. Clean Removal on the Linux Transit Box
```bash
sudo systemctl disable --now pbr-transit-healthz.service pbr-transit-fw.service pbr-transit-rps.service nf-preface.service 2>/dev/null || true
sudo rmmod nf_preface 2>/dev/null || true
sudo cp -a /etc/netplan/01-transit-vlans.yaml.bak /etc/netplan/01-transit-vlans.yaml 2>/dev/null || sudo rm -f /etc/netplan/01-transit-vlans.yaml
sudo rm -f /etc/sysctl.d/99-pbr-transit.conf /etc/systemd/system.conf.d/watchdog.conf /etc/modprobe.d/nf_preface.conf
sudo rm -f /etc/systemd/system/pbr-transit-*.service /etc/systemd/system/nf-preface.service
sudo rm -f /usr/local/bin/pbr-transit-healthz.py /usr/local/sbin/pbr-transit-setup.sh
sudo ip -4 rule del pref 100 iif eth0.10 lookup 200 2>/dev/null || true
sudo ip -4 rule del pref 100 iif eth0.20 lookup 100 2>/dev/null || true
sudo ip -6 rule del pref 100 iif eth0.10 lookup 200 2>/dev/null || true
sudo ip -6 rule del pref 100 iif eth0.20 lookup 100 2>/dev/null || true
sudo iptables -D FORWARD -i eth0.10 -o eth0.20 -j ACCEPT 2>/dev/null || true
sudo iptables -D FORWARD -i eth0.20 -o eth0.10 -j ACCEPT 2>/dev/null || true
sudo ip6tables -D FORWARD -i eth0.10 -o eth0.20 -j ACCEPT 2>/dev/null || true
sudo ip6tables -D FORWARD -i eth0.20 -o eth0.10 -j ACCEPT 2>/dev/null || true
sudo iptables -D INPUT -i eth0.10 -s 10.254.10.1/32 -p tcp --dport 8099 -j ACCEPT 2>/dev/null || true
sudo sysctl --system
sudo netplan apply
sudo systemctl daemon-reload
```
