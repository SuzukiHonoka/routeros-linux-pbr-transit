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

### 3. Linux Silently Drops Asymmetric Policy-Routed Packets (`rp_filter`)
- **Symptom:** Packets enter `eth0.10` or `eth0.20` (visible in `tcpdump`) and vanish before `FORWARD`.
- **Root Cause:** Strict Reverse Path Filtering (`rp_filter=1`) checks the `main` routing table instead of the policy tables (`100` / `200`).
- **Fix:** Set `rp_filter=0` on `all`, `default`, `eth0.10`, and `eth0.20` (`linux-transit/sysctl/99-pbr-transit.conf`).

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
- **Symptom:** Throughput caps around ~500–650 Mbps while `cpu0` hits 100% `%soft` in `mpstat -P ALL 1`.
- **Fix:** `pbr-transit-rps.service` writes `f` (all 4 cores) to `/sys/class/net/eth0/queues/rx-0/rps_cpus`, spreading packet processing across all Cortex-A53 cores.
