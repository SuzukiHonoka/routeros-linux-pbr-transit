# RouterOS 7 + Single-Port Linux L3 Transit Loop (IPv4 + Dynamic IPv6-PD)

A production-tested, remote-safe architecture for inserting a **single-port Linux box** (such as an ARM64 SBC like an Amlogic S905D / Phicomm N1, Raspberry Pi, or mini-PC) inline behind a **MikroTik RouterOS 7** main router — enabling Linux-only kernel modules (e.g. `nf_preface`, custom Netfilter/eBPF/inspection modules) for **all LAN devices** while:

- Keeping **MikroTik RouterOS 7** in 100% control of **WAN dialing (PPPoE/DHCP), NAT/port-forwards, DHCPv4, dynamic IPv6-PD / SLAAC / RA, DNS redirect, and firewall**.
- Requiring **zero double NAT** and **zero physical rewiring** (works over a single 1 Gbps Ethernet port using two VLANs — even through an L2 switch with 802.1Q pass-through).
- **~650 Mbps measured** through the full loop on a 4-core ARM64 SBC (see [Measured throughput](#measured-throughput)).
- Surviving **dynamic ISP IPv6 prefix rotations automatically** with **zero scripts** (interface-based policy routing with `::/0`).
- Providing **5-layer automated remote failsafe** (RouterOS falls back to direct FastTrack routing within 15 seconds if the Linux box freezes, reboots, stops forwarding, or disables its module).

---

## Why Not a Same-Subnet Bypass Gateway (旁路由) or OpenWrt on MT7621?

| Approach | IPv4 | Dynamic Native IPv6 | Double NAT | Full 1G Speed w/ Netfilter | Keeps ROS DHCP + IPv6 Control |
|---|---:|---:|---:|---:|---:|
| **Same-subnet bypass gateway** (DHCP GW → Linux) | Yes | No *(IPv6 uses RA, not DHCP)* | Yes | ~940 Mbps | Partial *(loses IPv6 RA)* |
| **OpenWrt on MT7621** (replacing/fronting router) | Yes | Yes | Optional | No *(HWNAT bypasses Netfilter; SW caps ~300–500M)* | No |
| **WAN-side Linux dialer** | Yes | Yes | No | ~940 Mbps | Yes *(but high remote-lockout risk to migrate)* |
| **This Design: RouterOS 7 PBR Transit Loop** | **Yes** | **Yes (zero scripts)** | **No** | **~650 Mbps measured** on an ARM64 SBC | **Yes (100% remote-safe)** |

### Addressing the Single-Port 1G Bandwidth Myth
A common misconception is that a single 1 Gbps port split into two VLANs ("router-on-a-stick") caps throughput at 500 Mbps. **Gigabit Ethernet is full-duplex (1 Gbps RX + 1 Gbps TX simultaneously):**
- Downloading at ~940 Mbps: WAN→Linux (`VLAN 20 RX: 940 Mbps`) + Linux→LAN (`VLAN 10 TX: 940 Mbps`).
- Uploading at ~940 Mbps: LAN→Linux (`VLAN 10 RX: 940 Mbps`) + Linux→WAN (`VLAN 20 TX: 940 Mbps`).
- Bandwidth only splits toward 500/500 Mbps if you **simultaneously** saturate 1G download *and* 1G upload at the exact same instant.

These figures are the calculated limit of the wire (~910–940 Mbps of TCP payload one way), not a result.

### Measured throughput

| Setup | Hardware | Result |
|---|---|---|
| Full loop, several streams, tuned with `nic-tune.sh` | Phicomm N1 (Amlogic S905D, 4 cores, single-queue `meson8b-dwmac`) | ~650 Mbps (~1.3 Gbps RX+TX on the NIC) |
| Full loop, one stream, tuned | same | 564 Mbps |
| Full loop before tuning, one / several streams | same | 285 / 444 Mbps |

Method: `iperf3` TCP through the loop. Router CPU load was not recorded for these runs. It matters: looped TCP crosses the router **twice** and without FastTrack, so on a small router the router can be the limit. Measure yours with `/tool/profile` during a test.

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
│   ├── 02-pbr-loop-and-netwatch.rsc # Step 2: Address lists, selective FastTrack, TCP raw/mangle loop, probes & monitor
│   ├── 03-deadman-switch.rsc        # Step 3: Optional 10-minute auto-revert scheduler for safe cutovers
│   ├── 04-optional-udp-loop.rsc     # Step 4 (Optional): Extend PBR loop to non-management UDP (QUIC, WireGuard, etc.)
│   ├── 05-optional-short-return.rsc # Optional: loop only the first 64 KB of each connection's return traffic
│   └── 99-emergency-bypass.rsc      # Emergency <2s fail-open bypass & cleanup commands
├── spaceship-tproxy/                # Optional: foreign TCP + UDP through a Spaceship tunnel (TPROXY), CN traffic unchanged
├── tests/                           # Unit, namespace integration, and RouterOS CHR tests
└── linux-transit/
    ├── netplan/
    │   ├── 01-transit-vlans.yaml                 # Shared-bridge or hybrid vlan-filtering mode (untagged LAN + VLAN 10/20)
    │   └── 01-transit-vlans-dedicated-port.yaml  # Pure off-bridge trunk mode (no untagged LAN IP)
    ├── networkd/
    │   ├── 10-netplan-eth0.10.network.d/10-transit-policy.conf  # Netplan-safe systemd-networkd iif policy rules
    │   └── 10-netplan-eth0.20.network.d/10-transit-policy.conf
    ├── default/pbr-transit          # Settings shared by the services (port mode, module check)
    ├── modules-load/pbr-transit.conf # Loads nf_conntrack before sysctls are applied
    ├── sysctl/
    │   ├── 99-pbr-transit.conf
    │   └── 98-pbr-transit-short-return.conf  # Only with routeros/05
    ├── scripts/
    │   ├── transit-setup.sh         # Policy rules, routes, FORWARD/INPUT, probe SNAT ("remove" undoes it)
    │   ├── nic-tune.sh              # IRQ/RPS split for any core/queue count; stmmac-only extras; pause frames
    │   ├── healthz.py               # HTTP health endpoint (forwarding, VLANs, rules, routes, module)
    │   └── uninstall.sh             # Removes everything Phase 1 installs
    ├── systemd/
    │   ├── pbr-transit-fw.service
    │   ├── pbr-transit-rps.service  # Runs nic-tune.sh
    │   ├── pbr-transit-healthz.service
    │   ├── nf-preface.service       # Optional module loader service
    │   └── watchdog.conf            # Hardware watchdog drop-in
    └── modprobe/nf_preface.conf.example
```

---

## Quick Start (Phased Zero-Disconnect Rollout)

> **Before starting:** Save a RouterOS binary backup (`/system/backup/save name=pre-transit dont-encrypt=yes`) and text export (`/export file=pre-transit`), and always use **RouterOS Safe Mode (`Ctrl+X`)** when editing remotely.

### Phase 1: Prepare the Linux Transit Box (Zero Impact on Live Traffic)
1. Edit placeholders in `linux-transit/netplan/01-transit-vlans.yaml` (NIC name, management IP), install the `systemd-networkd` policy-rule drop-ins (so `netplan apply` never wipes `ip rule`s), and apply:
   ```bash
   sudo cp /etc/netplan/01-transit-vlans.yaml /etc/netplan/01-transit-vlans.yaml.bak 2>/dev/null || true
   sudo install -m 600 linux-transit/netplan/01-transit-vlans.yaml /etc/netplan/01-transit-vlans.yaml
   sudo cp -r linux-transit/networkd/* /etc/systemd/network/
   sudo netplan generate && sudo netplan apply
   ```
2. Install sysctl tuning, policy routing/firewall script, NIC/IRQ tuning script, health endpoint, systemd units, and watchdog:
   ```bash
   sudo install -m 644 linux-transit/default/pbr-transit /etc/default/pbr-transit   # then edit it: port mode, module check
   sudo install -m 644 linux-transit/modules-load/pbr-transit.conf /etc/modules-load.d/pbr-transit.conf
   sudo modprobe nf_conntrack
   sudo install -m 644 linux-transit/sysctl/99-pbr-transit.conf /etc/sysctl.d/99-pbr-transit.conf
   sudo sysctl --system
   sudo install -m 755 linux-transit/scripts/transit-setup.sh /usr/local/sbin/pbr-transit-setup.sh
   sudo install -m 755 linux-transit/scripts/nic-tune.sh /usr/local/sbin/pbr-transit-nic-tune.sh
   sudo install -m 755 linux-transit/scripts/healthz.py /usr/local/bin/pbr-transit-healthz.py
   sudo install -m 644 linux-transit/systemd/pbr-transit-*.service /etc/systemd/system/
   sudo mkdir -p /etc/systemd/system.conf.d
   sudo install -m 644 linux-transit/systemd/watchdog.conf /etc/systemd/system.conf.d/watchdog.conf
   sudo systemctl daemon-reload
   sudo systemctl enable --now pbr-transit-fw.service pbr-transit-rps.service pbr-transit-healthz.service
   ```
   *(If `irqbalance` is installed, reserve the NIC hardirq core and ban the NIC driver by name so Linux IRQ renumbering across reboots cannot undo pinning — see [Performance Tuning](#performance-tuning--hardware-notes).)*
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
2. Import `routeros/02-pbr-loop-and-netwatch.rsc` — all loop rules start `disabled=yes`. The `transit-monitor` scheduler enables them after 5 healthy checks in a row (~15-20s).
3. Verify IPv4 TCP, IPv6 TCP, DNS redirect, and counters (`tcpdump -i eth0.20` or `/proc/nf_preface/stats`).
4. **Run the failsafe drill:** Stop `pbr-transit-healthz.service` (or reboot the Linux box). Confirm RouterOS logs `[FAILSAFE]` within 15s, the canary stays online via direct RouterOS routing, and traffic automatically returns to the Linux box once healthy again.

### Phase 4: Whole-LAN Cutover
1. Arm `routeros/03-deadman-switch.rsc` (auto-reverts in 10 minutes if unconfirmed).
2. Expand `transit_clients` to `192.168.88.0/24` and `transit_clients6` to `2000::/3`.
3. Verify connectivity across LAN devices and disarm the dead-man scheduler:
   ```rsc
   /system/scheduler/remove [find name="transit-deadman"]
   ```

---

## Performance Tuning & Hardware Notes

### Dedicated RouterOS Port Options (Recommended When On-Site)
While the loop works cleanly over `bridge` through an existing switch, plugging the Linux box directly into a free RouterOS port (e.g. `ether6`) eliminates the switch hop and prevents VLAN 10/20 frames from flooding onto LAN switch ports. Pick the mode that fits your Linux box:

- **Hybrid Port via Hardware-Offloaded `bridge vlan-filtering=yes` (Best if the Linux box also runs L2 LAN services like mDNS / AirPlay / HomePod / Samba / Kodi):**
  1. Keep `ether6` on `bridge` (`pvid=1`, `hw=yes`), enable `tx-flow-control=auto rx-flow-control=auto` on `ether6`, and keep `vlan10-transit` / `vlan20-transit` parented on `bridge`.
  2. Add `/interface/bridge/vlan` entries restricting `vlan-ids=10` and `vlan-ids=20` strictly to `tagged=bridge,ether6`, then enable `/interface/bridge/set bridge vlan-filtering=yes` (one-time ~1s L2 blip, then 100% switch-chip hardware-offloaded with `H` flag).
  3. On Linux, keep `linux-transit/netplan/01-transit-vlans.yaml` so `eth0` stays natively on the `192.168.88.0/24` L2 LAN at wired 1 Gbps (`192.168.88.2`, mDNS/AirPlay work with Wi-Fi off) while VLAN 10/20 stay isolated strictly to `ether6`.
- **Pure Off-Bridge Trunk (Simplest if the Linux box is transit-only with no L2 LAN services):**
  1. Remove `ether6` from `bridge`, enable `tx-flow-control=auto rx-flow-control=auto`, and parent `vlan10-transit` / `vlan20-transit` directly on `ether6`.
  2. Keep the `transit-mgmt: track host on vlan10` / `vlan106` `raw` `accept` rules **ahead** of the `notrack return` rules (`routeros/02-pbr-loop-and-netwatch.rsc`) so SSH and outbound `apt`/DNS from `10.254.10.2` remain symmetrically tracked.
  3. On Linux, use `linux-transit/netplan/01-transit-vlans-dedicated-port.yaml` (`eth0` becomes a clean trunk; manage the box via `10.254.10.2`).

### IRQ/RPS Core Split & Single-NIC SBC Tuning (`nic-tune.sh`)
On single-queue ARM64 SBCs (such as Amlogic S905D `meson8b-dwmac` / `stmmac`), default settings often cap inline simultaneous RX+TX forwarding around ~285 Mbps single-stream / ~440 Mbps multi-stream due to **hardware RX FIFO overflows (`mmc_rx_fifo_overflow`)** and single-core softirq contention. Five targeted adjustments lifted verified full-loop throughput by **+98% single-stream (`285 → 564 Mbps`)** and **+46% multi-stream (`444 → ~650 Mbps`, ~1.3 Gbps aggregate RX+TX)**:

1. **Separate hardirq from RPS softirq (and disable `irqbalance` on single-NIC SBCs):**
   - `nic-tune.sh` finds the NIC IRQs in `/proc/interrupts` (ARM virtual IRQ numbers can shift across reboots) and derives CPU masks from the online CPUs. On a 4-core, single-queue board that pins hardirq/NAPI to `CPU3` and steers RPS to `CPU0–2` (`rps_cpus=7`, which beat both `rps=f` and `rps=0`). Multi-queue NICs get one CPU per queue.
   - A setting that cannot be applied is logged (`journalctl -u pbr-transit-rps`) and the rest still runs.
   - On single-NIC ARM SBCs where the Ethernet driver is compiled built-in (not a `.ko` module), `irqbalance --banmod=<driver>` does **not** prevent `irqbalance` from migrating the NIC IRQ. Disable `irqbalance` (`sudo systemctl disable --now irqbalance`) so your CPU pinning stays permanent across reboots.
   - Locking the **`performance`** CPU governor (`nic-tune.sh` default) eliminates frequency-ramp RX FIFO overflows and nearly doubled single-stream TCP throughput (`246 → 473+ Mbps` at ~57 °C under full load).
2. **802.3x Pause Flow Control (Dedicated or Hybrid Port Only):**
   - Set `TRANSIT_PORT_MODE=hybrid` or `dedicated` in `/etc/default/pbr-transit`. In the default `shared` mode the script leaves pause frames alone.
   - Enabling `rx on tx on` on the Linux NIC + `tx-flow-control=auto rx-flow-control=auto` on the dedicated RouterOS port lets the SBC MAC pause bursts briefly instead of dropping packets in its tiny RX FIFO (without causing head-of-line blocking on other LAN ports).
   Items 3 and 4 are applied only to `stmmac`/`dwmac` NICs, or with `SMALL_FIFO_TUNE=yes`.
3. **Lower RX Coalescing & Batch TX Completions:**
   - `ethtool -C eth0 rx-usecs 25 tx-usecs 1000 tx-frames 64` drains small RX FIFOs ~10× faster than typical `~250 µs` defaults while keeping TX interrupt overhead low.
4. **Disable `GRO`/`GSO`/`TSO` on Inline Forwarding Interfaces + `pfifo_fast`:**
   - On NICs lacking hardware TSO, `GRO` builds ~64 KB super-packets that software `GSO` immediately bursts back out TX in dozens of back-to-back frames, starving simultaneous RX DMA. Disabling `gro`/`gso`/`tso` on `eth0`, `eth0.10`, and `eth0.20`, switching to `pfifo_fast`, and raising `net.core.netdev_budget=600` significantly reduces retransmits.
5. **Flush Unused Legacy `iptables`/`ipset` Rules:**
   - Every new transit connection traverses `nat PREROUTING`/`POSTROUTING` and `mangle`. Remove unused legacy NAT/Docker/ipset chains on the transit box — while keeping Linux `conntrack` active if your Netfilter module relies on `ct_mark`.
6. **Why `nftables` Software Flow Offload (`flowtable` / SFO) Is Not Enabled by Default on Single-NIC SBCs:**
   - While SFO *can* safely coexist with `POST_ROUTING` Netfilter modules by gating `flow add @ft` on the module's completion mark (e.g. `ct mark & 0x40000000 == 0x40000000` on `devices = { eth0 }`), empirical A/B testing on a single-queue 4-core ARM64 SBC (`performance` governor) showed SFO serializes offloaded flows onto a single core (`CPU0 = 100%`, `445–514 Mbps`), whereas tuned multi-core RPS without SFO achieves higher throughput and lower total CPU (`627 Mbps`, `28.9%` total `%soft`). SFO may still be beneficial on fast single-core x86 CPUs or multi-queue NICs.

### Optional: Loop Only the Start of Each Download

`routeros/05-optional-short-return.rsc` (off by default) sends return traffic through the Linux box only until a connection has carried 64 KB, then straight to the client. It suits modules that act on the start of a connection: `nf_preface` acts on packets leaving `eth0.20`, so all it needs from the return path is the handshake.

- Set `net.netfilter.nf_conntrack_tcp_be_liberal=1` on the Linux box first (`sysctl/98-pbr-transit-short-return.conf`). Otherwise conntrack marks upload ACKs `INVALID`.
- Uploads still loop fully.
- Do not use it with modules that inspect whole flows.
- **Throughput gain not yet measured on real hardware.** Correctness was tested on RouterOS CHR and in a VM; see [tests](tests/README.md).

### Optional: Foreign Traffic Through a Tunnel

[`spaceship-tproxy/`](spaceship-tproxy/README.md) runs one [Spaceship](https://github.com/SuzukiHonoka/spaceship) client on the transit box and sends the LAN's foreign TCP and UDP traffic (IPv4 and IPv6) through it. CN traffic stays on the transit path, chosen hosts are never tunneled, and if the tunnel dies foreign traffic goes direct after about 25 s. LAN devices need no configuration.

---

## Documentation
- [5-Layer Failsafe Policy & Emergency Rollback Runbook](docs/failsafe-and-rollback.md)
- [Troubleshooting & Production Gotchas](docs/troubleshooting.md)
- [Optional: Foreign Traffic Through a Spaceship Tunnel (TPROXY)](spaceship-tproxy/README.md)

## License
MIT — see [LICENSE](LICENSE).
