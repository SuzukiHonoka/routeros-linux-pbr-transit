# ==============================================================================
# Emergency Instant Bypass (< 2 Seconds)
# ==============================================================================
# Disables Netwatch and all PBR loop rules, returning all LAN traffic to direct
# RouterOS FastTrack routing immediately.
# ==============================================================================

/tool/netwatch/disable [find name="transit-health"]
/ip/firewall/mangle/disable [find comment~"transit-loop"]
/ip/firewall/raw/disable [find comment~"transit-loop"]
/ipv6/firewall/mangle/disable [find comment~"transit-loop"]
/ipv6/firewall/raw/disable [find comment~"transit-loop"]
/ip/firewall/connection/remove [find connection-mark=transit-conn]
/ipv6/firewall/connection/remove [find connection-mark=transit-conn]
:log warning "[MANUAL-BYPASS] PBR transit loop disabled"
