# ==============================================================================
# Phase 2: RouterOS 7 Transit VLANs, IPs, PBR Routing Tables & Base Firewall
# ==============================================================================
# Zero impact on live traffic. Run in Safe Mode (Ctrl+X).
#
# Assumptions (adjust to match your router):
#   - LAN bridge is named "bridge" with vlan-filtering=no (or replace "bridge"
#     with a dedicated unused Ethernet port such as "ether6" removed from bridge)
#   - WAN interface list is named "WAN"
#   - Standard RouterOS defconf raw/filter comments exist; if you do not use
#     defconf raw firewall rules, you may omit the place-before= clauses.
# ==============================================================================

# 1. Transit VLAN interfaces (VLAN 10 = LAN-facing, VLAN 20 = WAN-facing)
#    Option A (Zero rewiring): parent on "bridge" with vlan-filtering=no (works through an L2 switch).
#    Option B (Pure off-bridge trunk): dedicate a free RouterOS port (e.g. ether6) removed
#    from bridge, with 802.3x flow control:
#      /interface/bridge/port/remove [find interface=ether6]
#      /interface/ethernet/set ether6 tx-flow-control=auto rx-flow-control=auto comment="pbr-transit-trunk"
#      (then set interface=ether6 on vlan10-transit and vlan20-transit below)
#    Option C (Recommended when the Linux box ALSO runs L2 LAN services like mDNS/AirPlay/Samba):
#    Keep ether6 on "bridge" as a hardware-offloaded hybrid port (pvid=1 untagged LAN +
#    tagged VLAN 10/20 restricted strictly to bridge + ether6 — zero flooding to LAN switches!):
#      /interface/ethernet/set ether6 tx-flow-control=auto rx-flow-control=auto comment="pbr-transit-hybrid"
#      /interface/bridge/vlan/add bridge=bridge vlan-ids=10 tagged=bridge,ether6 comment="pbr-transit: LAN-side"
#      /interface/bridge/vlan/add bridge=bridge vlan-ids=20 tagged=bridge,ether6 comment="pbr-transit: WAN-side"
#      /interface/bridge/set bridge vlan-filtering=yes   # one-time ~1s L2 blip, then HW-offloaded
#      (keep interface=bridge on vlan10-transit and vlan20-transit below)
/interface/vlan/add name=vlan10-transit vlan-id=10 interface=bridge comment="pbr-transit: LAN-side"
/interface/vlan/add name=vlan20-transit vlan-id=20 interface=bridge comment="pbr-transit: WAN-side"

# 2. Transit IPv4 & IPv6 ULA addresses (never advertise RAs on transit VLANs)
/ip/address/add address=10.254.10.1/30 interface=vlan10-transit comment="pbr-transit-lan"
/ip/address/add address=10.254.20.1/30 interface=vlan20-transit comment="pbr-transit-wan"
/ipv6/address/add address=fd10:beef:10::1/64 interface=vlan10-transit advertise=no comment="pbr-transit-lan6"
/ipv6/address/add address=fd10:beef:20::1/64 interface=vlan20-transit advertise=no comment="pbr-transit-wan6"

# 3. PBR routing tables & default routes (zero hardcoded ISP IPv6 prefix!)
/routing/table/add name=via-transit-out fib
/routing/table/add name=via-transit-in fib

/ip/route/add dst-address=0.0.0.0/0 gateway=10.254.10.2 routing-table=via-transit-out comment="pbr-transit-out"
/ip/route/add dst-address=0.0.0.0/0 gateway=10.254.20.2 routing-table=via-transit-in comment="pbr-transit-in"
/ipv6/route/add dst-address=::/0 gateway=fd10:beef:10::2%vlan10-transit routing-table=via-transit-out comment="pbr-transit-out6"
/ipv6/route/add dst-address=::/0 gateway=fd10:beef:20::2%vlan20-transit routing-table=via-transit-in comment="pbr-transit-in6"

# 4. Allow transit VLANs in RouterOS raw firewall (required if defconf "drop the rest" is active)
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit action=accept comment="transit-mgmt: allow vlan10" place-before=[find comment="defconf: drop the rest"]
/ip/firewall/raw/add chain=prerouting in-interface=vlan20-transit action=accept comment="transit-data: allow vlan20" place-before=[find comment="defconf: drop the rest"]
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit action=accept comment="transit-mgmt: allow vlan106" place-before=[find comment="defconf: drop the rest"]
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan20-transit action=accept comment="transit-data: allow vlan206" place-before=[find comment="defconf: drop the rest"]

# 5. Allow new outbound IPv6 connections returning from vlan20 toward WAN
/ipv6/firewall/filter/add chain=forward in-interface=vlan20-transit out-interface-list=WAN action=accept comment="transit-data: allow vlan20 to WAN6" place-before=[find chain=forward comment="defconf: drop everything else not coming from LAN"]
