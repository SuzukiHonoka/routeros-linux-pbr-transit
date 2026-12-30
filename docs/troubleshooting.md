# Troubleshooting & Production Gotchas

Real-world issues encountered while deploying and verifying this architecture on RouterOS 7 + Linux (Ubuntu/Armbian):

---

### 1. IPv4 Works Outbound, but Return Traffic Skips the Linux Box (IPv6 Works Fine)
- **Symptom:** RouterOS `mangle` shows packets on outbound steering and `vlan20` `mark-connection`, `0` packets on WAN return `mark-routing`, and Linux `nf_conntrack` never sees `ESTABLISHED` IPv4 flows.
- **Root Cause:** In Linux/RouterOS Netfilter hook order, **`mangle prerouting` (priority `-150`) runs BEFORE `nat prerouting` (priority `-100`)**. For NATted IPv4 return packets arriving on WAN, the destination IP during `mangle prerouting` is still the router's own WAN IP (`dst-address-type=local`) until `nat prerouting` un-masquerades it. Adding `dst-address-type=!local` to the IPv4 WAN return rule causes every NATted reply to miss the rule.
- **Fix:** Omit `dst-address-type=!local` on the **IPv4** WAN return rule (`in-interface-list=WAN connection-mark=transit-conn`). Because `transit-conn` is only stamped on forwarded flows, packets destined to RouterOS itself never match it.

### 2. IPv6 Transit Packets Silently Dropped on the Linux Box
- **Symptom:** IPv4 passes through the Linux box, IPv6 pings work to `fd10:beef:10::2` / `fd10:beef:20::2`, but forwarded IPv6 stalls.
- **Root Cause:** Docker or host firewall scripts often set `ip6tables` `FORWARD` policy to `DROP` (even when IPv4 `FORWARD` is `ACCEPT`).
- **Fix:** `transit-setup.sh` explicitly inserts `ACCEPT` rules at position 1 of both `iptables` and `ip6tables` `FORWARD` for `eth0.10 ↔ eth0.20`.

### 3. Packets Enter `eth0.10` or `eth0.20` and Vanish Before `FORWARD`
- **Symptom:** Packets are visible in `tcpdump` on a transit VLAN but never reach the `FORWARD` counters, or leave through the wrong interface.
- **Root Cause:** Usually a missing `iif` policy rule. The packet then uses the `main` table.
- **Fix:** Check `ip -N rule`: both `iif eth0.10 lookup 200` and `iif eth0.20 lookup 100` must be present. Re-run `pbr-transit-setup.sh` if not; see also item 12.
- **About `rp_filter`:** forwarding works even with strict `rp_filter=1` while both rules exist, because the reverse lookup uses them too. With a rule missing, `rp_filter=0` does not help. The sysctl file still turns it off, so other local rules cannot trip it.
- **Sysctl names:** write `net.ipv4.conf.eth0/10.rp_filter`, not `eth0.10`. The dotted form is read as interface `eth0` and never applied.

### 4. RouterOS Strict `raw` Firewall (`defconf: drop the rest`) Drops Transit VLANs
- **Symptom:** Transit pings (`10.254.10.2` / `10.254.20.2`) time out even though L2 VLANs are up.
- **Root Cause:** Hardened RouterOS `defconf` raw firewalls only `accept` `in-interface-list=LAN` and `WAN`, dropping everything else at the bottom.
- **Fix:** `01-transit-vlans.rsc` adds explicit `accept` rules for `vlan10-transit` and `vlan20-transit` before `defconf: drop the rest`, and `02-pbr-loop-and-netwatch.rsc` places `raw notrack` rules *before* `defconf: accept everything else from LAN` and *before* `transit-mgmt: allow vlan10`.

### 5. RouterOS IPv6 `forward` Rule (`drop in-interface-list=!LAN`) Blocks `vlan20 → WAN`
- **Symptom:** Outbound IPv6 leaves the Linux box on `eth0.20` and reaches RouterOS `vlan20-transit`, then gets dropped.
- **Root Cause:** Default RouterOS IPv6 `forward` firewall drops any `new` connection not originating from `in-interface-list=LAN`.
- **Fix:** `01-transit-vlans.rsc` inserts `chain=forward in-interface=vlan20-transit out-interface-list=WAN action=accept` directly above `defconf: drop everything else not coming from LAN` (qualified with `chain=forward`, since `input` often shares the same comment!).

### 6. RouterOS DNS Redirect (`dst-nat` Port 53) Breaks Under `raw notrack`
- **Symptom:** Hardcoded external DNS queries (e.g. `8.8.8.8:53`) stop redirecting to your internal DNS server.
- **Root Cause:** `action=notrack` bypasses both `conntrack` and `nat` (`dst-nat`).
- **Fix:** Exclude `dst-port=!53` from both `raw notrack` and `mangle` steering rules on `bridge`.

### 7. Duplicate `ip rule` Entries When Named Tables Exist in `/etc/iproute2/rt_tables`
- **Symptom:** Re-running `transit-setup.sh` duplicates `iif eth0.10 lookup 200` if table `200` already has a custom name in `/etc/iproute2/rt_tables`.
- **Fix:** `transit-setup.sh` uses `ip -N` (numeric table IDs) when checking whether rules already exist.

### 8. Single-Core Softirq Bottleneck on ARM SBCs Near 1 Gbps
- **Symptom:** Throughput caps around ~430 Mbps while one CPU core saturates `%soft` in `mpstat -P ALL 1`.
- **Fix:** `pbr-transit-rps.service` runs `nic-tune.sh`, which gives the NIC hardirq/NAPI its own core and steers RPS softirqs to the remaining ones. On a 4-core board (`CPU3` and `rps_cpus=7`) this outperformed both `rps=0` and `rps=f`.

### 9. SSH or Outbound `apt`/DNS Breaks When Managing the Box at `10.254.10.2` (Dedicated Port Mode)
- **Symptom:** After moving the transit box off `bridge` to a dedicated RouterOS port, `ping 10.254.10.2` works, but SSH from LAN (`192.168.88.0/24 → 10.254.10.2`) hangs after handshake or outbound DNS to LAN fails.
- **Root Cause:** Two subtle interactions:
  1. On RouterOS, the `notrack return TCP/UDP from vlan10` rule matches `in-interface=vlan10-transit dst-address=192.168.88.0/24` — which accidentally `notrack`s return packets originating from the Linux host itself (`src-address=10.254.10.2`), causing asymmetric conntrack state (`SYN_SENT` / `invalid` drops).
  2. On Linux, if a secondary interface (e.g. Wi-Fi fallback) holds a connected `192.168.88.0/24` route in `main`, replies from `10.254.10.2` exit the wrong interface.
- **Fix:**
  1. Place `action=accept in-interface=vlan10-transit src-address=10.254.10.2` (and IPv6 `fd10:beef:10::2/128`) **before** the `notrack return` rules in RouterOS `raw` (`02-pbr-loop-and-netwatch.rsc`).
  2. Keep the `pref 95 from 10.254.10.2/32 lookup 100` (and IPv6 `fd10:beef:10::2/128`) rules with connected `/30` & `/64` routes in `transit-setup.sh`.

### 10. `irqbalance` Undoes Manual IRQ Pinning After Reboot
- **Symptom:** NIC IRQ pinning works initially, but after a reboot `eth0` shifts to a different Linux virtual IRQ number (e.g. `21 → 25`) and `irqbalance` moves it onto an RPS worker core (even when `--banmod=<driver>` is configured for a built-in ARM platform driver like `meson8b-dwmac`).
- **Fix:** Never hardcode `--banirq=<num>`. Let `nic-tune.sh` resolve the live IRQ dynamically from `/proc/interrupts`, and on single-NIC ARM SBCs simply disable `irqbalance` (`sudo systemctl disable --now irqbalance`) so it never fights manual hardirq/RPS isolation.

### 11. Hardware RX FIFO Overflows (`mmc_rx_fifo_overflow`) & Retransmits on `stmmac` ARM SBCs
- **Symptom:** Single-direction `iperf3` reaches ~900 Mbps, but simultaneous RX+TX inline forwarding (`eth0.10 ↔ eth0.20`) plateaus around ~440 Mbps with heavy TCP retransmits even though CPUs still show >50% idle, and `ethtool -S eth0` shows `mmc_rx_fifo_overflow` rising 1:1 with retransmits.
- **Root Cause:** SoC GMACs like Amlogic `meson8b-dwmac` (`stmmac`) have a tiny hardware RX FIFO (`4–8 KB`), high default RX coalescing (`~246 µs`), and no hardware TSO — so `GRO` aggregates ~64 KB super-packets that software `GSO` bursts out TX, starving concurrent RX DMA.
- **Fix:** `nic-tune.sh` enables 802.3x flow control when `TRANSIT_PORT_MODE` is `hybrid` or `dedicated` (paired with `tx-flow-control=auto rx-flow-control=auto` on the dedicated RouterOS port), drops `rx-usecs` to `25` (`~24 µs`), disables `gro`/`gso`/`tso` on `eth0` and VLAN sub-interfaces, switches to `pfifo_fast`, and raises `net.core.netdev_budget=600` (`99-pbr-transit.conf`).

### 12. Running `netplan apply` Silently Wipes `ip rule`s and Breaks IPv6/IPv4 Transit
- **Symptom:** After running `sudo netplan apply`, `healthz` still returned `200 OK` (on older setups), `ping6` to the internet still worked (ICMP bypasses the loop), but all forwarded IPv6 TCP/UDP timed out and `ip6tables` `FORWARD` drop counters climbed (`IN=eth0.10 OUT=eth0` or `wlan0`).
- **Root Cause:** `netplan apply` reloads `systemd-networkd`, which flushes dynamic `ip rule`s added only by an external shell script (`transit-setup.sh`), causing `eth0.10` packets to fall back to the `main` routing table instead of `table 200`. Note also that Netplan's native `routing-policy:` schema does **not** emit `IncomingInterface=`, so never put a bare `from: 0.0.0.0/0` or `::/0` policy rule in Netplan YAML.
- **Fix (2 layers):**
  1. Install the `systemd-networkd` drop-ins (`linux-transit/networkd/10-netplan-eth0.{10,20}.network.d/10-transit-policy.conf`) with explicit `IncomingInterface=eth0.10` / `eth0.20` and `Family=both` so `systemd-networkd` itself maintains the `ip rule`s across every `netplan apply` and reload.
  2. `healthz.py` now explicitly checks `rules_v4` and `rules_v6` (`ip -N -4/-6 rule show`) and returns `HTTP 503` if policy rules ever disappear, ensuring RouterOS Netwatch fails open automatically.

### 13. L2 mDNS / AirPlay / HomePod Discovery Breaks on a Pure Off-Bridge Port
- **Symptom:** After moving the transit box to an off-bridge RouterOS port (and turning off Wi-Fi), L2 discovery tools (Avahi / AirPlay / HomePod) on the Linux box can no longer discover devices on the `192.168.88.0/24` LAN.
- **Root Cause:** mDNS (`224.0.0.251:5353`, `TTL=1`) does not cross L3 routed boundaries.
- **Fix:** Use the **hybrid port** mode (`routeros/01-transit-vlans.rsc`, Option C): keep the dedicated port on `bridge` (`pvid=1`, `hw=yes`), pin VLAN `10` & `20` strictly to `tagged=bridge,<port>` in `/interface/bridge/vlan`, and enable `bridge vlan-filtering=yes` (hardware-offloaded). The Linux box keeps native wired 1G L2 LAN access (`192.168.88.2`) for mDNS/AirPlay while VLAN 10/20 never flood to your switch.

### 14. IPv6 Between Two LAN Subnets Fails While the Loop Is On
- **Root Cause:** LAN-to-LAN IPv6 uses public addresses. If the delegated prefix is not bypassed, that traffic is steered to Linux and dropped by the router on its way back.
- **Fix:** `routeros/02` bypasses the address list `lan_prefixes6`, which the DHCPv6 client fills through `prefix-address-lists`. Check it with `/ipv6/firewall/address-list/print where list=lan_prefixes6`. With a static prefix, add it by hand.

### 15. The Loop Turns Itself Back On
- **Root Cause:** `transit-monitor` enables every disabled rule whose comment contains `transit-loop` while the box is healthy.
- **Fix:** Disable the `transit-monitor` scheduler, or run `routeros/99-emergency-bypass.rsc`.

### 16. Rebooting the Linux Box Resets All RouterOS Switch Ports (RB5009 / Marvell `88E6393X`)
- **Symptom:** ~5 seconds after starting a reboot on a small-FIFO ARM SBC (`meson8b-dwmac`) connected to a flow-controlled RB5009 port (`tx/rx-flow-control=auto`), every active port on `switch1` (`ether*`, `sfp-sfpplus1`) logs `link down` simultaneously for ~3 s, dropping PPPoE WAN and rotating the public IP while RouterOS itself does not reboot.
- **Root Cause:** While the SBC kernel halts, its NIC RX DMA stops draining while the PHY is still up; because RouterOS `transit-monitor` takes ~9–12 s to fail open, the SBC blasts continuous 802.3x XOFF PAUSE frames into the RB5009 port. With `switch1` `cpu-flow-control=yes`, the congested `88E6393X` back-pressures `switch1-cpu` until the 5 s TX watchdog resets the entire switch chip.
- **Fix (both sides):**
  1. On RouterOS, disable switch-to-CPU flow control so one stalled port cannot back-pressure the CPU bus (port-level flow control on the transit port stays active for normal microsecond bursts):
     `/interface/ethernet/switch/set switch1 cpu-flow-control=no`
  2. On the Linux box, `pbr-transit-healthz.service` stops before `pbr-transit-rps.service`, whose `ExecStop` (`nic-tune.sh stop`) drains for `SHUTDOWN_DRAIN_SECONDS` (default `15`) during shutdown so RouterOS fails open first, then turns off pause frames (`ethtool -A eth0 autoneg off rx off tx off`) before halt.

### 17. The Loop Stays Off After a Reboot Although `healthz` Returns 200
- **Symptom:** `transit-path4` or `transit-path6` stays down. On the box, `tcpdump -ni eth0.20 icmp6` shows hundreds of probes per second from `fd10:beef:10::1`, and the probe's `SNAT` rule has 0 hits.
- **Root Cause:** A probe was forwarded before its `SNAT` rule existed. NAT is decided on a connection's first packet. The probe then loops between router and box, which keeps that conntrack entry alive, so the rule is never used.
- **Fix:** Use the current `transit-setup.sh`: it adds `SNAT` before it allows forwarding, and deletes stale probe entries (needs `conntrack`). By hand: `sudo conntrack -D -f ipv6 -d fd10:beef:30::1`.
