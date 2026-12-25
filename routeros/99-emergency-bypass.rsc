# ==============================================================================
# Emergency Instant Bypass (< 2 Seconds)
# ==============================================================================
# Disables the health monitor and all PBR loop rules, returning all LAN traffic to direct
# RouterOS FastTrack routing immediately.
# ==============================================================================
# Open connections are not removed: they keep their NAT entry and continue directly.
#
# Undo: enable the "transit-monitor" scheduler and the three transit-* Netwatch
# entries; the monitor turns the loop back on once the box is healthy.

/system/scheduler/disable [find name="transit-monitor"]
/tool/netwatch/disable [find name~"^transit-(health|path4|path6)\$"]
/ip/firewall/mangle/disable [find comment~"transit-loop"]
/ipv6/firewall/raw/disable [find comment~"transit-loop"]
:delay 1s
/ipv6/firewall/mangle/disable [find comment~"transit-loop"]
/ip/firewall/raw/disable [find comment~"transit-loop"]
:log warning "[MANUAL-BYPASS] PBR transit loop disabled"
