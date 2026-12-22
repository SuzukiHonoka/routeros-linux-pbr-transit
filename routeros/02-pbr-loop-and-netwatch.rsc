# ==============================================================================
# Phase 3: RouterOS 7 PBR Loop, Selective FastTrack & Netwatch Fail-Open
# ==============================================================================
# BEFORE IMPORTING, REPLACE THESE PLACEHOLDERS:
#   - 00:00:5E:00:53:02    -> MAC address of your Linux transit box's eth0 NIC
#   - 192.168.88.2         -> Management IP of your Linux transit box
#   - 192.168.88.249       -> Phase 3 canary test IPv4 (expand to 192.168.88.0/24 in Phase 4)
#   - 2001:db8:abcd::249   -> Phase 3 canary test IPv6 (expand to 2000::/3 in Phase 4)
#   - 192.168.88.0/24      -> Your LAN subnet
#
# All "transit-loop" rules are created disabled=yes; Netwatch automatically
# enables them once http://10.254.10.2:8099/healthz returns HTTP 200 OK.
# ==============================================================================

# 1. Address Lists
/ip/firewall/address-list/add list=transit_clients address=192.168.88.249 comment="canary-v4 (replace with 192.168.88.0/24 after verification)"
/ipv6/firewall/address-list/add list=transit_clients6 address=2001:db8:abcd::249/128 comment="canary-v6 (replace with 2000::/3 after verification)"

# Destinations that must NEVER enter the transit loop (local, mgmt, VPN, transit)
/ip/firewall/address-list/add list=transit_bypass_dst address=192.168.88.0/24 comment="transit-bypass: LAN"
/ip/firewall/address-list/add list=transit_bypass_dst address=192.168.1.0/24 comment="transit-bypass: modem-mgmt"
/ip/firewall/address-list/add list=transit_bypass_dst address=10.0.0.0/24 comment="transit-bypass: vpn-subnet"
/ip/firewall/address-list/add list=transit_bypass_dst address=10.254.10.0/30 comment="transit-bypass: vlan10"
/ip/firewall/address-list/add list=transit_bypass_dst address=10.254.20.0/30 comment="transit-bypass: vlan20"

# Sources that must NEVER enter the transit loop (Linux box itself, VPN clients, etc.)
/ip/firewall/address-list/add list=transit_bypass_src address=192.168.88.2 comment="transit-box-self"
/ip/firewall/address-list/add list=transit_bypass_src address=10.0.0.0/24 comment="transit-bypass: vpn-clients"

# 2. Selective FastTrack / FastTrack6 (only transit-marked connections skip FastTrack)
/ip/firewall/filter/set [find comment="defconf: fasttrack"] connection-mark=no-mark
/ipv6/firewall/filter/set [find comment="defconf: fasttrack6"] connection-mark=no-mark

# 3. IPv4 raw (must sit BEFORE "defconf: accept everything else from LAN" and "transit-mgmt: allow vlan10")
/ip/firewall/raw/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac" place-before=[find comment="defconf: accept everything else from LAN"]
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_bypass_src action=accept comment="transit-exempt-src" place-before=[find comment="defconf: accept everything else from LAN"]
# Optional: permanently exempt an internal server's remote SSH/VPN TCP ports:
# /ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address=192.168.88.100 src-port=22,443 action=accept comment="transit-exempt-server-mgmt" place-before=[find comment="transit-exempt-src"]
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients dst-address-type=!local dst-address-list=!transit_bypass_dst dst-port=!53 action=notrack disabled=yes comment="transit-loop: notrack outbound TCP" place-before=[find comment="defconf: accept everything else from LAN"]
# Track Linux host management/update traffic on vlan10-transit (must sit BEFORE notrack return rules!)
# Prevents asymmetric conntrack drops when managing the transit box via 10.254.10.2 (dedicated port mode).
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit src-address=10.254.10.2 action=accept comment="transit-mgmt: track host on vlan10" place-before=[find comment="transit-mgmt: allow vlan10"]
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit protocol=tcp dst-address=192.168.88.0/24 action=notrack disabled=yes comment="transit-loop: notrack return TCP from vlan10" place-before=[find comment="transit-mgmt: allow vlan10"]

# 4. IPv4 mangle
/ip/firewall/mangle/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac"
/ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_bypass_src action=accept comment="transit-exempt-src"
# Optional: match the same internal server remote-management port exemption here:
# /ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=tcp src-address=192.168.88.100 src-port=22,443 action=accept comment="transit-exempt-server-mgmt" place-before=[find comment="transit-exempt-src"]
/ip/firewall/mangle/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients dst-address-type=!local dst-address-list=!transit_bypass_dst dst-port=!53 action=mark-routing new-routing-mark=via-transit-out passthrough=no disabled=yes comment="transit-loop: steer outbound TCP"
/ip/firewall/mangle/add chain=prerouting in-interface=vlan20-transit protocol=tcp connection-state=new action=mark-connection new-connection-mark=transit-conn passthrough=yes disabled=yes comment="transit-loop: mark conn from vlan20"
# Optional: also steer specific inbound dst-nat ports (e.g. HTTPS 443/8443) through the transit box:
# /ip/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=tcp dst-port=443,8443 connection-state=new action=mark-connection new-connection-mark=transit-conn passthrough=yes disabled=yes comment="transit-loop: mark inbound server TCP"
# CRITICAL: Do NOT add dst-address-type=!local on the IPv4 WAN return rule!
# mangle prerouting runs BEFORE nat prerouting un-masquerade, so NATted return
# packets still carry the router's WAN IP (local) at this hook.
/ip/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=tcp connection-mark=transit-conn action=mark-routing new-routing-mark=via-transit-in passthrough=no disabled=yes comment="transit-loop: steer return TCP"

# 5. IPv6 raw
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac6" place-before=[find comment="defconf: accept everything else from LAN"]
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients6 dst-address-type=!local dst-address=!fc00::/7 dst-port=!53 action=notrack disabled=yes comment="transit-loop: notrack outbound TCP6" place-before=[find comment="defconf: accept everything else from LAN"]
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit src-address=fd10:beef:10::2/128 action=accept comment="transit-mgmt: track host on vlan106" place-before=[find comment="transit-mgmt: allow vlan106"]
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit protocol=tcp action=notrack disabled=yes comment="transit-loop: notrack return TCP6 from vlan10" place-before=[find comment="transit-mgmt: allow vlan106"]

# 6. IPv6 mangle (dynamic IPv6-PD safe — zero hardcoded ISP prefix!)
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac6"
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients6 dst-address-type=!local dst-address=!fc00::/7 dst-port=!53 action=mark-routing new-routing-mark=via-transit-out passthrough=no disabled=yes comment="transit-loop: steer outbound TCP6"
/ipv6/firewall/mangle/add chain=prerouting in-interface=vlan20-transit protocol=tcp connection-state=new action=mark-connection new-connection-mark=transit-conn passthrough=yes disabled=yes comment="transit-loop: mark conn6 from vlan20"
/ipv6/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=tcp connection-mark=transit-conn dst-address-type=!local action=mark-routing new-routing-mark=via-transit-in passthrough=no disabled=yes comment="transit-loop: steer return TCP6"

# 7. Automated Fail-Open & Auto-Recovery (Layer 3 Failsafe)
/tool/netwatch/add name="transit-health" type=http-get host=10.254.10.2 port=8099 interval=5s timeout=2s startup-delay=10s \
    down-script={/ip/firewall/mangle/disable [find comment~"transit-loop"]; /ip/firewall/raw/disable [find comment~"transit-loop"]; /ipv6/firewall/mangle/disable [find comment~"transit-loop"]; /ipv6/firewall/raw/disable [find comment~"transit-loop"]; /ip/firewall/connection/remove [find connection-mark=transit-conn]; /ipv6/firewall/connection/remove [find connection-mark=transit-conn]; :log warning "[FAILSAFE] Transit box unhealthy - bypassed to direct RouterOS routing"} \
    up-script={/ip/firewall/raw/enable [find comment~"transit-loop"]; /ipv6/firewall/raw/enable [find comment~"transit-loop"]; /ip/firewall/mangle/enable [find comment~"transit-loop"]; /ipv6/firewall/mangle/enable [find comment~"transit-loop"]; :log info "[FAILSAFE] Transit box healthy - PBR loop enabled"}
