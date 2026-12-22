# RouterOS 7 + Single-Port Linux L3 Transit Loop (IPv4 + Dynamic IPv6-PD)

A production-tested, remote-safe architecture for inserting a **single-port Linux box** (such as an ARM64 SBC like an Amlogic S905D / Phicomm N1, Raspberry Pi, or mini-PC) inline behind a **MikroTik RouterOS 7** main router — enabling Linux-only kernel modules (e.g. `nf_preface`, custom Netfilter/eBPF/inspection modules) for **all LAN devices** while:

- Keeping **MikroTik RouterOS 7** in 100% control of **WAN dialing (PPPoE/DHCP), NAT/port-forwards, DHCPv4, dynamic IPv6-PD / SLAAC / RA, DNS redirect, and firewall**.
- Requiring **zero double NAT** and **zero physical rewiring** (works over a single 1 Gbps Ethernet port using two VLANs — even through an L2 switch with 802.1Q pass-through).
- Achieving **~900–940 Mbps unidirectional throughput** on a single 1 Gbps NIC (1G Ethernet is **full-duplex**: 1G RX + 1G TX simultaneously across the two VLANs).
- Surviving **dynamic ISP IPv6 prefix rotations automatically** with **zero scripts** (interface-based policy routing with `::/0`).
- Providing **5-layer automated remote failsafe** (automatic RouterOS Netwatch fail-open to direct FastTrack routing in ~15 seconds if the Linux box freezes, reboots, or disables its module).

---

## Why Not a Same-Subnet Bypass Gateway (旁路由) or OpenWrt on MT7621?

| Approach | IPv4 | Dynamic Native IPv6 | Double NAT | Full 1G Speed w/ Netfilter | Keeps ROS DHCP + IPv6 Control |
|---|---:|---:|---:|---:|---:|
| **Same-subnet bypass gateway** (DHCP GW → Linux) | Yes | No *(IPv6 uses RA, not DHCP)* | Yes | ~940 Mbps | Partial *(loses IPv6 RA)* |
| **OpenWrt on MT7621** (replacing/fronting router) | Yes | Yes | Optional | No *(HWNAT bypasses Netfilter; SW caps ~300–500M)* | No |
| **WAN-side Linux dialer** | Yes | Yes | No | ~940 Mbps | Yes *(but high remote-lockout risk to migrate)* |
| **This Design: RouterOS 7 PBR Transit Loop** | **Yes** | **Yes (zero scripts)** | **No** | **~900–940 Mbps** | **Yes (100% remote-safe)** |

### Addressing the Single-Port 1G Bandwidth Myth
A common misconception is that a single 1 Gbps port split into two VLANs ("router-on-a-stick") caps throughput at 500 Mbps. **Gigabit Ethernet is full-duplex (1 Gbps RX + 1 Gbps TX simultaneously):**
- Downloading at ~940 Mbps: WAN→Linux (`VLAN 20 RX: 940 Mbps`) + Linux→LAN (`VLAN 10 TX: 940 Mbps`).
- Uploading at ~940 Mbps: LAN→Linux (`VLAN 10 RX: 940 Mbps`) + Linux→WAN (`VLAN 20 TX: 940 Mbps`).
- Bandwidth only splits toward 500/500 Mbps if you **simultaneously** saturate 1G download *and* 1G upload at the exact same instant.

---

## Architecture & Symmetric Packet Flow

```mermaid
flowchart LR
    LAN["LAN Devices (bridge)\n192.168.88.0/24\nDynamic ISP IPv6 /64"]
    RB_IN["RouterOS 7: bridge\n(raw: notrack TCP)\n(mangle: via-transit-out)"]
    LINUX["Single-Port Linux Box\neth0.10 (table 200) → eth0.20\n[Netfilter module on oif=eth0.20]\neth0.20 (table 100) → eth0.10"]
    RB_OUT["RouterOS 7: vlan20 ↔ WAN\n(tracked + conn-mark=transit-conn)\n(existing NAT + MSS + filter)"]
    WAN["ISP WAN\nPPPoE / DHCPv6-PD"]

    LAN -->|"Outbound TCP"| RB_IN
    RB_IN -->|"vlan10 (10.254.10.0/30)"| LINUX
    LINUX -->|"eth0.20 (10.254.20.0/30)"| RB_OUT
    RB_OUT -->|"NAT / IPv6 forward"| WAN

    WAN -.->|"Return TCP (conn-mark=transit-conn)"| RB_OUT
    RB_OUT -.->|"vlan20 (via-transit-in)"| LINUX
    LINUX -.->|"eth0.10 (table 100)"| RB_IN
    RB_IN -.->|"notrack → bridge"| LAN
```

### Key Design Tricks That Make Everything Work Cleanly

1. **`raw notrack` on the `bridge ↔ vlan10` leg prevents conntrack/NAT collisions:**
   Every looped packet traverses RouterOS twice. Without `notrack` on the first pass (`bridge → vlan10`), RouterOS would create an un-NATted conntrack entry on Pass 1 and skip `masquerade` on Pass 2 (`vlan20 → WAN`). Keeping `bridge ↔ vlan10` untracked ensures RouterOS only tracks and NATs the `vlan20 ↔ WAN` leg, so all existing outbound `masquerade` and inbound `dst-nat` port forwards keep working untouched.
2. **Selective FastTrack via `connection-mark=transit-conn`:**
   FastTrack/FastTrack6 skips `mangle prerouting`. Stamping `connection-mark=transit-conn` on connections entering `vlan20` and adding `connection-mark=no-mark` to RouterOS's FastTrack rules bypasses FastTrack **only** for looped TCP flows. All UDP, management, WireGuard/VPN, and fail-open traffic retains full FastTrack.
3. **IPv4 Return Hook Order (`mangle prerouting` runs BEFORE `nat prerouting`):**
   On NATted IPv4 return packets from WAN, `mangle prerouting` sees the router's WAN IP (`dst-address-type=local`) *before* `nat prerouting` un-masquerades it. Therefore, the IPv4 WAN return rule matches `in-interface-list=WAN connection-mark=transit-conn` **without** `dst-address-type=!local`. (Because `transit-conn` is only ever stamped on forwarded flows, traffic to RouterOS itself never matches.)
4. **Zero-Script Dynamic IPv6-PD Support:**
   - RouterOS uses `::/0` in both `via-transit-out` and `via-transit-in`, and matches `2000::/3` (any global unicast IPv6) on `bridge` while excluding `fc00::/7` (ULA) and `local`.
   - Linux uses two isolated policy tables (`table 100` for `iif eth0.20 → eth0.10`, `table 200` for `iif eth0.10 → eth0.20`), each containing only a `default` route.
   - Neither device ever hardcodes the ISP's delegated IPv6 prefix.
5. **Untouched Management Interface on the Linux Box:**
   Because transit forwarding uses `table 100` and `table 200` (priority `100`), the Linux box's `main` table stays on its untagged `eth0` management IP (`192.168.88.2/24`). SSH, updates, and monitoring never conflict with transit traffic, and RouterOS exempts the Linux box's MAC address so its own traffic never loops back to itself.
6. **TCP-Only Scope (Optional):**
   By default, rules steer `protocol=tcp` only — ideal for TCP-focused kernel modules (like `nf_preface`) because UDP VPNs (WireGuard, Tailscale), DNS (`UDP 53`), NTP, and gaming UDP stay directly on RouterOS FastTrack and serve as unbreakable out-of-band remote access.

---

## Repository Layout

```text
.
├── README.md
├── LICENSE
├── docs/
│   ├── failsafe-and-rollback.md     # 5-layer remote failsafe design & emergency rollback runbook
│   └── troubleshooting.md           # Production gotchas & diagnostic commands
├── routeros/
│   ├── 01-transit-vlans.rsc         # Step 1: VLANs, transit IPs, PBR tables, raw & IPv6 forward accepts
│   ├── 02-pbr-loop-and-netwatch.rsc # Step 2: Address lists, selective FastTrack, TCP raw/mangle loop & Netwatch
│   ├── 03-deadman-switch.rsc        # Step 3: Optional 10-minute auto-revert scheduler for safe cutovers
│   ├── 04-optional-udp-loop.rsc     # Step 4 (Optional): Extend PBR loop to non-management UDP (QUIC, WireGuard, etc.)
│   └── 99-emergency-bypass.rsc      # Emergency <2s fail-open bypass & cleanup commands
└── linux-transit/
    ├── netplan/01-transit-vlans.yaml
    ├── sysctl/99-pbr-transit.conf
    ├── scripts/
    │   ├── transit-setup.sh         # Idempotent numeric ip -N policy rules + iptables/ip6tables FORWARD/INPUT
    │   └── healthz.py               # HTTP health endpoint for RouterOS Netwatch (port 8099)
    ├── systemd/
    │   ├── pbr-transit-fw.service
    │   ├── pbr-transit-rps.service  # Multi-core RPS steering for ARM SBCs
    │   ├── pbr-transit-healthz.service
    │   ├── nf-preface.service       # Optional module loader service
    │   └── watchdog.conf            # Hardware watchdog drop-in
    └── modprobe/nf_preface.conf.example
```

---

## Quick Start (Phased Zero-Disconnect Rollout)

> **Before starting:** Save a RouterOS binary backup (`/system/backup/save name=pre-transit dont-encrypt=yes`) and text export (`/export file=pre-transit`), and always use **RouterOS Safe Mode (`Ctrl+X`)** when editing remotely.

### Phase 1: Prepare the Linux Transit Box (Zero Impact on Live Traffic)
1. Edit placeholders in `linux-transit/netplan/01-transit-vlans.yaml` (NIC name, management IP) and apply:
   ```bash
   sudo cp /etc/netplan/01-transit-vlans.yaml /etc/netplan/01-transit-vlans.yaml.bak 2>/dev/null || true
   sudo install -m 600 linux-transit/netplan/01-transit-vlans.yaml /etc/netplan/01-transit-vlans.yaml
   sudo netplan generate && sudo netplan apply
   ```
2. Install sysctl tuning, policy routing/firewall script, health endpoint, RPS, and watchdog:
   ```bash
   sudo install -m 644 linux-transit/sysctl/99-pbr-transit.conf /etc/sysctl.d/99-pbr-transit.conf
   sudo sysctl --system
   sudo install -m 755 linux-transit/scripts/transit-setup.sh /usr/local/sbin/pbr-transit-setup.sh
   sudo install -m 755 linux-transit/scripts/healthz.py /usr/local/bin/pbr-transit-healthz.py
   sudo install -m 644 linux-transit/systemd/pbr-transit-*.service /etc/systemd/system/
   sudo mkdir -p /etc/systemd/system.conf.d
   sudo install -m 644 linux-transit/systemd/watchdog.conf /etc/systemd/system.conf.d/watchdog.conf
   sudo systemctl daemon-reload
   sudo systemctl enable --now pbr-transit-fw.service pbr-transit-rps.service pbr-transit-healthz.service
   ```
3. *(Optional, if using `nf_preface`)*: Build/install `nf_preface.ko`, install `linux-transit/modprobe/nf_preface.conf.example` to `/etc/modprobe.d/nf_preface.conf` (keeping `observe_only=1` during canary testing, `oif=eth0.20`), and enable `nf-preface.service`.
4. Verify locally on the Linux box:
   ```bash
   curl -i http://10.254.10.2:8099/healthz
   # Expected: HTTP/1.0 200 OK
   ```

### Phase 2: Bring Up RouterOS Transit VLANs & Test L2 Connectivity
1. Review `routeros/01-transit-vlans.rsc` (adjust `interface=bridge` if using a dedicated physical port instead of a shared bridge/switch).
2. Import on RouterOS and test connectivity:
   ```rsc
   /import file-name=01-transit-vlans.rsc
   /ping 10.254.10.2 count=3
   /ping 10.254.20.2 count=3
   /ping fd10:beef:10::2 count=3
   /ping fd10:beef:20::2 count=3
   /tool/fetch url="http://10.254.10.2:8099/healthz" output=user
   ```
   *(If pings fail across a managed switch, verify whether 802.1Q VLAN filtering is enabled on the switch and tag VLANs `10` & `20` on the RouterOS and Linux switch ports.)*

### Phase 3: Canary Test & Live Failsafe Drill
1. Edit the placeholders at the top of `routeros/02-pbr-loop-and-netwatch.rsc` (`<LINUX_TRANSIT_MAC>`, `<CANARY_IPV4>`, `<CANARY_IPV6>`, and any management server exemptions).
2. Import `routeros/02-pbr-loop-and-netwatch.rsc` — all loop rules start `disabled=yes` and are automatically enabled by Netwatch once `http://10.254.10.2:8099/healthz` returns `200 OK`.
3. Verify IPv4 TCP, IPv6 TCP, DNS redirect, and counters (`tcpdump -i eth0.20` or `/proc/nf_preface/stats`).
4. **Run the failsafe drill:** Stop `pbr-transit-healthz.service` (or reboot the Linux box). Confirm RouterOS Netwatch logs `[FAILSAFE]` within ~10–15s, the canary stays online via direct RouterOS routing, and traffic automatically returns to the Linux box once healthy again.

### Phase 4: Whole-LAN Cutover
1. Arm `routeros/03-deadman-switch.rsc` (auto-reverts in 10 minutes if unconfirmed).
2. Expand `transit_clients` to `192.168.88.0/24` and `transit_clients6` to `2000::/3`.
3. Verify connectivity across LAN devices and disarm the dead-man scheduler:
   ```rsc
   /system/scheduler/remove [find name="transit-deadman"]
   ```

---

## Documentation
- [5-Layer Failsafe Policy & Emergency Rollback Runbook](docs/failsafe-and-rollback.md)
- [Troubleshooting & Production Gotchas](docs/troubleshooting.md)

## License
MIT — see [LICENSE](LICENSE).
