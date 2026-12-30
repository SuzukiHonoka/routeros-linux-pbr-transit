# ==============================================================================
# Phase 2: RouterOS 7 Transit VLANs, IPs, PBR Routing Tables & Base Firewall
# ==============================================================================
# Zero impact on live traffic. Run in Safe Mode (Ctrl+X).
#
# Assumptions (adjust to match your router):
#   - LAN bridge is named "bridge" with vlan-filtering=no (or replace "bridge"
#     with a dedicated unused Ethernet port such as "ether6" removed from bridge)
#   - WAN interface list is named "WAN"
# The defconf raw/filter rules are optional: when they exist, the new rules are
# moved in front of them.
# ==============================================================================

# 1. Transit VLAN interfaces (VLAN 10 = LAN-facing, VLAN 20 = WAN-facing)
#    Option A (Zero rewiring): parent on "bridge" with vlan-filtering=no (works through an L2 switch).
#    Option B (Pure off-bridge trunk): dedicate a free RouterOS port (e.g. ether6) removed
#    from bridge, with 802.3x flow control (on switched routers like RB5009, also set
#    `/interface/ethernet/switch/set switch1 cpu-flow-control=no` so a halting transit NIC
#    cannot back-pressure the CPU bus and reset all switch ports):
#      /interface/bridge/port/remove [find interface=ether6]
#      /interface/ethernet/set ether6 tx-flow-control=auto rx-flow-control=auto comment="pbr-transit-trunk"
#      /interface/ethernet/switch/set switch1 cpu-flow-control=no
#      (then set interface=ether6 on vlan10-transit and vlan20-transit below)
#    Option C (Recommended when the Linux box ALSO runs L2 LAN services like mDNS/AirPlay/Samba):
#    Keep ether6 on "bridge" as a hardware-offloaded hybrid port (pvid=1 untagged LAN +
#    tagged VLAN 10/20 restricted strictly to bridge + ether6 — zero flooding to LAN switches!):
#      /interface/ethernet/set ether6 tx-flow-control=auto rx-flow-control=auto comment="pbr-transit-hybrid"
#      /interface/ethernet/switch/set switch1 cpu-flow-control=no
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

# 4. Path probe: an address the router can only reach through the Linux box.
#    router -> vlan10 -> Linux -> vlan20 -> router (dst-nat to itself) and back.
#    Linux rewrites the probe's source (transit-setup.sh), so the second pass is a
#    new connection here instead of matching the first. It never leaves the router,
#    so an ISP outage cannot fail it.
/ip/route/add dst-address=10.254.30.1/32 gateway=10.254.10.2 comment="pbr-transit-path-probe"
/ipv6/route/add dst-address=fd10:beef:30::1/128 gateway=fd10:beef:10::2%vlan10-transit comment="pbr-transit-path-probe6"
/ip/firewall/nat/add chain=dstnat in-interface=vlan20-transit dst-address=10.254.30.1 action=dst-nat to-addresses=10.254.20.1 comment="transit-path-probe"
/ipv6/firewall/nat/add chain=dstnat in-interface=vlan20-transit dst-address=fd10:beef:30::1/128 action=dst-nat to-address=fd10:beef:20::1/128 comment="transit-path-probe6"
/ip/firewall/filter/add chain=input in-interface=vlan20-transit src-address=10.254.20.2 protocol=icmp action=accept comment="transit-path-probe"
/ipv6/firewall/filter/add chain=input in-interface=vlan20-transit src-address=fd10:beef:20::2/128 protocol=icmpv6 action=accept comment="transit-path-probe6"

# 5. Allow transit VLANs in the raw firewall (needed if "defconf: drop the rest" is active)
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit action=accept comment="transit-mgmt: allow vlan10"
/ip/firewall/raw/add chain=prerouting in-interface=vlan20-transit action=accept comment="transit-data: allow vlan20"
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit action=accept comment="transit-mgmt: allow vlan106"
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan20-transit action=accept comment="transit-data: allow vlan206"

#    The path probe goes first of all: MikroTik's advanced raw example rate-limits ICMP
#    from all sources together, so pings from the internet would starve the probe.
/ip/firewall/raw/add chain=prerouting in-interface=vlan20-transit src-address=10.254.20.2 protocol=icmp action=accept comment="transit-path-probe"
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit src-address=10.254.30.1 protocol=icmp action=accept comment="transit-path-probe"
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan20-transit src-address=fd10:beef:20::2/128 protocol=icmpv6 action=accept comment="transit-path-probe6"
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit src-address=fd10:beef:30::1/128 protocol=icmpv6 action=accept comment="transit-path-probe6"

# 6. Allow new outbound IPv6 connections returning from vlan20 toward WAN
/ipv6/firewall/filter/add chain=forward in-interface=vlan20-transit out-interface-list=WAN action=accept comment="transit-data: allow vlan20 to WAN6"

# 7. Move the rules above in front of the first drop they must precede, if there is one
{
    :local a [/ip/firewall/raw/find comment="defconf: drop the rest"]
    :if ([:len $a] > 0) do={ :foreach c in={"transit-mgmt: allow vlan10";"transit-data: allow vlan20"} do={ /ip/firewall/raw/move [find comment=$c] destination=[:pick $a 0] } }
    :set a [/ipv6/firewall/raw/find comment="defconf: drop the rest"]
    :if ([:len $a] > 0) do={ :foreach c in={"transit-mgmt: allow vlan106";"transit-data: allow vlan206"} do={ /ipv6/firewall/raw/move [find comment=$c] destination=[:pick $a 0] } }
    :set a [/ip/firewall/raw/find where !dynamic && comment!="transit-path-probe"]
    :if ([:len $a] > 0) do={ /ip/firewall/raw/move [find comment="transit-path-probe"] destination=[:pick $a 0] }
    :set a [/ipv6/firewall/raw/find where !dynamic && comment!="transit-path-probe6"]
    :if ([:len $a] > 0) do={ /ipv6/firewall/raw/move [find comment="transit-path-probe6"] destination=[:pick $a 0] }
    :set a [/ip/firewall/filter/find chain=input action=drop !dynamic]
    :if ([:len $a] > 0) do={ /ip/firewall/filter/move [find comment="transit-path-probe"] destination=[:pick $a 0] }
    :set a [/ipv6/firewall/filter/find chain=input action=drop !dynamic]
    :if ([:len $a] > 0) do={ /ipv6/firewall/filter/move [find comment="transit-path-probe6"] destination=[:pick $a 0] }
    # Named rule first (chain=forward matters: input uses the same comment), else the last forward drop.
    :set a [/ipv6/firewall/filter/find chain=forward comment="defconf: drop everything else not coming from LAN"]
    :if ([:len $a] = 0) do={ :set a [/ipv6/firewall/filter/find chain=forward action=drop !dynamic]; :if ([:len $a] > 0) do={ :set a [:pick $a ([:len $a] - 1)] } }
    :if ([:len $a] > 0) do={ /ipv6/firewall/filter/move [find comment="transit-data: allow vlan20 to WAN6"] destination=[:pick $a 0] }
}
