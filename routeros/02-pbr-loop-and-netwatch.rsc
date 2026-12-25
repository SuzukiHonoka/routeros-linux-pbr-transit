# ==============================================================================
# Phase 3: RouterOS 7 PBR Loop, Selective FastTrack & Netwatch Fail-Open
# ==============================================================================
# BEFORE IMPORTING, REPLACE THESE PLACEHOLDERS:
#   - 00:00:5E:00:53:02    -> MAC address of your Linux transit box's eth0 NIC
#   - 192.168.88.2         -> Management IP of your Linux transit box
#   - 192.168.88.249       -> Phase 3 canary test IPv4 (expand to 192.168.88.0/24 in Phase 4)
#   - 2001:db8:abcd::249   -> Phase 3 canary test IPv6 (expand to 2000::/3 in Phase 4)
#   - prefix list step     -> see "lan_prefixes6" in section 1 if you have several LAN subnets
#
# Install the Linux side first: the path probe needs the SNAT rules that the
# current transit-setup.sh adds.
#
# All "transit-loop" rules are created disabled=yes. The transit-monitor scheduler
# enables them after several healthy checks in a row and disables them after
# several failed ones.
# ==============================================================================

# 1. Address Lists
/ip/firewall/address-list/add list=transit_clients address=192.168.88.249 comment="canary-v4 (replace with 192.168.88.0/24 after verification)"
/ipv6/firewall/address-list/add list=transit_clients6 address=2001:db8:abcd::249/128 comment="canary-v6 (replace with 2000::/3 after verification)"

# Destinations that must NEVER enter the transit loop. All private, CGNAT, link-local
# and multicast ranges are listed, so every LAN, VPN and modem subnet is covered.
:foreach net in={"10.0.0.0/8";"172.16.0.0/12";"192.168.0.0/16";"100.64.0.0/10";"169.254.0.0/16";"224.0.0.0/3"} do={
    /ip/firewall/address-list/add list=transit_bypass_dst address=$net comment="transit-bypass: non-public"
}

# IPv6 LAN-to-LAN traffic uses public addresses, so the delegated prefix must be
# bypassed too. RouterOS fills this list from DHCPv6-PD and keeps it current:
/ipv6/firewall/address-list/add list=lan_prefixes6 address=fc00::/7 comment="transit-bypass: ULA"
:foreach c in=[/ipv6/dhcp-client/find request~"prefix"] do={
    :local lists [/ipv6/dhcp-client/get $c prefix-address-lists]
    :if ([:typeof [:find $lists "lan_prefixes6"]] = "nil") do={ /ipv6/dhcp-client/set $c prefix-address-lists=($lists, "lan_prefixes6") }
}
# Static prefix instead of DHCPv6-PD? Add it by hand:
# /ipv6/firewall/address-list/add list=lan_prefixes6 address=2001:db8:abcd::/48 comment="transit-bypass: LAN prefix"

# Sources that must NEVER enter the transit loop (Linux box itself, VPN clients, etc.)
/ip/firewall/address-list/add list=transit_bypass_src address=192.168.88.2 comment="transit-box-self"
/ip/firewall/address-list/add list=transit_bypass_src address=10.0.0.0/24 comment="transit-bypass: vpn-clients"

# 2. Selective FastTrack / FastTrack6 (only transit-marked connections skip FastTrack)
/ip/firewall/filter/set [find action=fasttrack-connection !connection-mark] connection-mark=no-mark
/ipv6/firewall/filter/set [find action=fasttrack-connection !connection-mark] connection-mark=no-mark

# 3. IPv4 raw (section 7 moves these in front of the accept rules they must precede)
/ip/firewall/raw/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac"
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_bypass_src action=accept comment="transit-exempt-src"
# Optional: permanently exempt an internal server's remote SSH/VPN TCP ports:
# /ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address=192.168.88.100 src-port=22,443 action=accept comment="transit-exempt-server-mgmt" place-before=[find comment="transit-exempt-src"]
/ip/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients dst-address-type=!local dst-address-list=!transit_bypass_dst dst-port=!53 action=notrack disabled=yes comment="transit-loop: notrack outbound TCP"
# Track Linux host management/update traffic on vlan10-transit (must sit BEFORE notrack return rules!)
# Prevents asymmetric conntrack drops when managing the transit box via 10.254.10.2 (dedicated port mode).
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit src-address=10.254.10.2 action=accept comment="transit-mgmt: track host on vlan10"
/ip/firewall/raw/add chain=prerouting in-interface=vlan10-transit protocol=tcp dst-address-list=transit_clients action=notrack disabled=yes comment="transit-loop: notrack return TCP from vlan10"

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
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac6"
/ipv6/firewall/raw/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients6 dst-address-type=!local dst-address-list=!lan_prefixes6 dst-port=!53 action=notrack disabled=yes comment="transit-loop: notrack outbound TCP6"
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit src-address=fd10:beef:10::2/128 action=accept comment="transit-mgmt: track host on vlan106"
/ipv6/firewall/raw/add chain=prerouting in-interface=vlan10-transit protocol=tcp action=notrack disabled=yes comment="transit-loop: notrack return TCP6 from vlan10"

# 6. IPv6 mangle (dynamic IPv6-PD safe — zero hardcoded ISP prefix!)
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge src-mac-address=00:00:5E:00:53:02 action=accept comment="transit-exempt-mac6"
/ipv6/firewall/mangle/add chain=prerouting in-interface=bridge protocol=tcp src-address-list=transit_clients6 dst-address-type=!local dst-address-list=!lan_prefixes6 dst-port=!53 action=mark-routing new-routing-mark=via-transit-out passthrough=no disabled=yes comment="transit-loop: steer outbound TCP6"
/ipv6/firewall/mangle/add chain=prerouting in-interface=vlan20-transit protocol=tcp connection-state=new action=mark-connection new-connection-mark=transit-conn passthrough=yes disabled=yes comment="transit-loop: mark conn6 from vlan20"
/ipv6/firewall/mangle/add chain=prerouting in-interface-list=WAN protocol=tcp connection-mark=transit-conn dst-address-type=!local action=mark-routing new-routing-mark=via-transit-in passthrough=no disabled=yes comment="transit-loop: steer return TCP6"

# 7. Rule order: raw rules must precede the accept rules that would end processing
{
    :local a [/ip/firewall/raw/find comment="defconf: accept everything else from LAN"]
    :if ([:len $a] > 0) do={ :foreach c in={"transit-exempt-mac";"transit-exempt-src";"transit-loop: notrack outbound TCP"} do={ /ip/firewall/raw/move [find comment=$c] destination=[:pick $a 0] } }
    :set a [/ip/firewall/raw/find comment="transit-mgmt: allow vlan10"]
    :if ([:len $a] > 0) do={ :foreach c in={"transit-mgmt: track host on vlan10";"transit-loop: notrack return TCP from vlan10"} do={ /ip/firewall/raw/move [find comment=$c] destination=[:pick $a 0] } }
    :set a [/ipv6/firewall/raw/find comment="defconf: accept everything else from LAN"]
    :if ([:len $a] > 0) do={ :foreach c in={"transit-exempt-mac6";"transit-loop: notrack outbound TCP6"} do={ /ipv6/firewall/raw/move [find comment=$c] destination=[:pick $a 0] } }
    :set a [/ipv6/firewall/raw/find comment="transit-mgmt: allow vlan106"]
    :if ([:len $a] > 0) do={ :foreach c in={"transit-mgmt: track host on vlan106";"transit-loop: notrack return TCP6 from vlan10"} do={ /ipv6/firewall/raw/move [find comment=$c] destination=[:pick $a 0] } }
}

# 8. Automated fail-open and recovery (Layer 3 failsafe)
#    Three probes; all must be up for the loop to run:
#      transit-health  configuration checks reported by the Linux box
#      transit-path4/6 pings that are actually forwarded through the box, both ways;
#                      down only if all 3 are lost, so a busy link is not a failure
/tool/netwatch/add name="transit-health" type=http-get host=10.254.10.2 port=8099 interval=2s timeout=2s startup-delay=5s comment="pbr-transit"
/tool/netwatch/add name="transit-path4" type=icmp host=10.254.30.1 interval=2s timeout=1s packet-count=3 packet-interval=100ms thr-loss-percent=99 startup-delay=5s comment="pbr-transit"
/tool/netwatch/add name="transit-path6" type=icmp host=fd10:beef:30::1 interval=2s timeout=1s packet-count=3 packet-interval=100ms thr-loss-percent=99 startup-delay=5s comment="pbr-transit"

#    transit-monitor reads the probes every 3s, longer than one probe cycle, so a
#    single lost probe is seen at most once.
#      3 bad readings in a row  -> disable the loop; open connections continue directly
#      5 good readings in a row -> enable any transit-loop rule that is disabled
#    It keeps no "current state": rules added later (routeros/04) are picked up by
#    themselves, and only while the box is healthy.
#    To hold the loop off, disable this scheduler (routeros/99 does).
/system/script/add name=transit-monitor policy=read,write,test,policy source={
    :global transitBad
    :global transitGood
    :if ([:typeof $transitBad] != "num") do={ :set transitBad 0 }
    :if ([:typeof $transitGood] != "num") do={ :set transitGood 0 }
    # Start over after a pause (reboot, manual bypass): old readings prove nothing
    :global transitLastRun
    :local now [/system/resource/get uptime]
    :if ([:typeof $transitLastRun] != "time") do={ :set transitLastRun $now }
    :if (($now < $transitLastRun) || (($now - $transitLastRun) > 10s)) do={ :set transitBad 0; :set transitGood 0 }
    :set transitLastRun $now
    :local down ""
    :local unknown false
    :foreach n in={"transit-health";"transit-path4";"transit-path6"} do={
        :foreach w in=[/tool/netwatch/find name=$n !disabled] do={
            :local st [/tool/netwatch/get $w status]
            :if ($st = "down") do={ :set down "$down $n" } else={ :if ($st != "up") do={ :set unknown true } }
        }
    }
    :if ([:len [/tool/netwatch/find name="transit-health" !disabled]] = 0) do={ :set unknown true }
    :if ([:len $down] > 0) do={
        :set transitGood 0
        :if ($transitBad < 3) do={ :set transitBad ($transitBad + 1) }
    } else={
        :if ($unknown) do={
            :set transitGood 0
        } else={
            :set transitBad 0
            :if ($transitGood < 5) do={ :set transitGood ($transitGood + 1) }
        }
    }
    :if ($transitBad >= 3) do={
        :local n ([:len [/ip/firewall/mangle/find comment~"transit-loop" !disabled]] + [:len [/ip/firewall/raw/find comment~"transit-loop" !disabled]] + [:len [/ipv6/firewall/mangle/find comment~"transit-loop" !disabled]] + [:len [/ipv6/firewall/raw/find comment~"transit-loop" !disabled]])
        :if ($n > 0) do={
            # Reverse of the enable order below, for the same reasons
            :do { /ip/firewall/mangle/disable [find comment~"transit-loop"] } on-error={}
            :do { /ipv6/firewall/raw/disable [find comment~"transit-loop"] } on-error={}
            :delay 1s
            :do { /ipv6/firewall/mangle/disable [find comment~"transit-loop"] } on-error={}
            :do { /ip/firewall/raw/disable [find comment~"transit-loop"] } on-error={}
            :log warning "[FAILSAFE] Transit box unhealthy ($down ) - bypassed to direct RouterOS routing"
            # Connections are left alone on purpose: with their NAT entry intact they
            # continue over the direct path. Removing the entries would cut them.
        }
    }
    :if ($transitGood >= 5) do={
        :local n ([:len [/ip/firewall/mangle/find comment~"transit-loop" disabled]] + [:len [/ip/firewall/raw/find comment~"transit-loop" disabled]] + [:len [/ipv6/firewall/mangle/find comment~"transit-loop" disabled]] + [:len [/ipv6/firewall/raw/find comment~"transit-loop" disabled]])
        :if ($n > 0) do={
            # RouterOS applies raw and mangle up to 1s apart, hence the delay.
            # IPv4: raw first. Steering tracked packets would create un-NATted connections.
            # IPv6: mangle first. Without NAT, untracked ACKs would reach the server directly
            # while conntrack misses them; a fast download then outruns the TCP window that
            # conntrack knows, and every later packet is dropped as invalid.
            /ip/firewall/raw/enable [find comment~"transit-loop"]
            /ipv6/firewall/mangle/enable [find comment~"transit-loop"]
            :delay 1s
            # A bypass stops the scheduler first. Check before and after enabling, so
            # one that arrives at any point here still ends with every rule off.
            :local stopped do={ :return ([:len [/system/scheduler/find name="transit-monitor" !disabled]] = 0) }
            :if (![$stopped]) do={
                /ip/firewall/mangle/enable [find comment~"transit-loop"]
                /ipv6/firewall/raw/enable [find comment~"transit-loop"]
            }
            :if ([$stopped]) do={
                /ip/firewall/mangle/disable [find comment~"transit-loop"]
                /ipv6/firewall/raw/disable [find comment~"transit-loop"]
                :delay 1s
                /ipv6/firewall/mangle/disable [find comment~"transit-loop"]
                /ip/firewall/raw/disable [find comment~"transit-loop"]
            } else={
                :log info "[FAILSAFE] Transit box healthy - PBR loop enabled"
            }
        }
    }
}
#    The "policy" permission is required: without it RouterOS resets the counters on every run.
/system/scheduler/add name=transit-monitor interval=3s start-time=startup policy=read,write,test,policy on-event="/system/script/run transit-monitor" comment="pbr-transit"
