# ==============================================================================
# Emergency Instant Bypass (< 2 Seconds)
# ==============================================================================
# Disables the health monitor and all PBR loop rules, returning all LAN traffic to direct
# RouterOS FastTrack routing immediately.
# ==============================================================================
# Undo: enable the "transit-monitor" scheduler and the three transit-* Netwatch
# entries; the monitor turns the loop back on once the box is healthy.

/system/scheduler/disable [find name="transit-monitor"]
/tool/netwatch/disable [find name~"^transit-(health|path4|path6)\$"]
/ip/firewall/mangle/disable [find comment~"transit-loop"]
/ipv6/firewall/mangle/disable [find comment~"transit-loop"]
/ip/firewall/raw/disable [find comment~"transit-loop"]
/ipv6/firewall/raw/disable [find comment~"transit-loop"]
# One guard per entry: a connection that expires meanwhile must not stop the rest
:foreach i in=[/ip/firewall/connection/find connection-mark=transit-conn] do={ :do { /ip/firewall/connection/remove $i } on-error={} }
:foreach i in=[/ipv6/firewall/connection/find connection-mark=transit-conn] do={ :do { /ipv6/firewall/connection/remove $i } on-error={} }
:log warning "[MANUAL-BYPASS] PBR transit loop disabled"
