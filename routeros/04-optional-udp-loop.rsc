# ==============================================================================
# Optional Extension: Add Non-Management UDP (QUIC, WireGuard, etc.) to the Loop
# ==============================================================================
# Run AFTER 01-transit-vlans.rsc and 02-pbr-loop-and-netwatch.rsc are verified.
#
# Keeps core infrastructure & out-of-band remote access UDP ports bypassed:
#   - 53    : DNS (preserves RouterOS dst-nat DNS redirect)
#   - 67,68 : DHCPv4
#   - 123   : NTP
#   - 546,547 : DHCPv6
#   - 41641 : Tailscale (or replace with your out-of-band VPN port)
#
# All new rules use comment~"transit-loop" so existing Netwatch fail-open and
# dead-man's switch scripts automatically cover both TCP and UDP.
# ==============================================================================

# 1. IPv4 UDP raw (exempt bypass_src + core/remote-mgmt UDP ports)
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp src-address-list=transit_bypass_src action=accept comment="transit-exempt-src-udp" place-before=[find comment="defconf: accept everything else from LAN"]
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp dst-port=53,67,68,123,41641 action=accept comment="transit-exempt-udp-dstports" place-before=[find comment="defconf: accept everything else from LAN"]
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp src-port=53,67,68,123,41641 action=accept comment="transit-exempt-udp-srcports" place-before=[find comment="defconf: accept everything else from LAN"]
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp src-address-list=transit_clients dst-address-type=!local dst-address-list=!transit_bypass_dst action=notrack comment="transit-loop: notrack outbound UDP" place-before=[find comment="defconf: accept everything else from LAN"]
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit protocol=udp dst-address=192.168.88.0/24 action=notrack comment="transit-loop: notrack return UDP from vlan10" place-before=[find comment="transit-mgmt: allow vlan10"]

# 2. IPv4 UDP mangle
/ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp src-address-list=transit_bypass_src action=accept comment="transit-exempt-src-udp"
/ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp dst-port=53,67,68,123,41641 action=accept comment="transit-exempt-udp-dstports"
/ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp src-port=53,67,68,123,41641 action=accept comment="transit-exempt-udp-srcports"
/ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp src-address-list=transit_clients dst-address-type=!local dst-address-list=!transit_bypass_dst action=mark-routing new-routing-mark=via-transit-out passthrough=no comment="transit-loop: steer outbound UDP"
/ip/firewall/mangle/add chain=prerouting in-interface=vlan20-transit protocol=udp connection-mark=no-mark action=mark-connection new-connection-mark=transit-conn passthrough=yes comment="transit-loop: mark UDP conn from vlan20"
# Optional: steer specific inbound dst-nat UDP ports (e.g. WireGuard 51820) through transit:
# /ip/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=udp dst-port=51820 connection-mark=no-mark action=mark-connection new-connection-mark=transit-conn passthrough=yes comment="transit-loop: mark inbound server UDP"
# CRITICAL: Omit dst-address-type=!local on IPv4 WAN return (mangle runs before nat un-masquerade)
/ip/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=udp connection-mark=transit-conn action=mark-routing new-routing-mark=via-transit-in passthrough=no comment="transit-loop: steer return UDP"

# 3. IPv6 UDP raw (exempt core/remote-mgmt UDP ports)
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp dst-port=53,123,546,547,41641 action=accept comment="transit-exempt-udp6-dstports" place-before=[find comment="defconf: accept everything else from LAN"]
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp src-port=53,123,546,547,41641 action=accept comment="transit-exempt-udp6-srcports" place-before=[find comment="defconf: accept everything else from LAN"]
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge protocol=udp src-address-list=transit_clients6 dst-address-type=!local dst-address=!fc00::/7 action=notrack comment="transit-loop: notrack outbound UDP6" place-before=[find comment="defconf: accept everything else from LAN"]
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit protocol=udp action=notrack comment="transit-loop: notrack return UDP6 from vlan10" place-before=[find comment="transit-mgmt: allow vlan106"]

# 4. IPv6 UDP mangle (dynamic IPv6-PD safe)
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp dst-port=53,123,546,547,41641 action=accept comment="transit-exempt-udp6-dstports"
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp src-port=53,123,546,547,41641 action=accept comment="transit-exempt-udp6-srcports"
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge protocol=udp src-address-list=transit_clients6 dst-address-type=!local dst-address=!fc00::/7 action=mark-routing new-routing-mark=via-transit-out passthrough=no comment="transit-loop: steer outbound UDP6"
/ipv6/firewall/mangle/add chain=prerouting in-interface=vlan20-transit protocol=udp connection-mark=no-mark action=mark-connection new-connection-mark=transit-conn passthrough=yes comment="transit-loop: mark UDP6 conn from vlan20"
/ipv6/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=udp connection-mark=transit-conn dst-address-type=!local action=mark-routing new-routing-mark=via-transit-in passthrough=no comment="transit-loop: steer return UDP6"
