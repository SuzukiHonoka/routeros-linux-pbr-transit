# ==============================================================================
# Pre-Cutover 10-Minute Dead-Man's Switch (Layer 2 Failsafe)
# ==============================================================================
# Arm immediately before widening transit_clients to the entire LAN remotely.
# If you do not remove this scheduler entry within 10 minutes, RouterOS
# automatically disables Netwatch and all transit-loop rules.
#
# Disarm once verified:
#   /system/scheduler/remove [find name="transit-deadman"]
# ==============================================================================

/system/scheduler/add name=transit-deadman interval=10m on-event={
    /tool/netwatch/disable [find name="transit-health"]
    /ip/firewall/mangle/disable [find comment~"transit-loop"]
    /ip/firewall/raw/disable [find comment~"transit-loop"]
    /ipv6/firewall/mangle/disable [find comment~"transit-loop"]
    /ipv6/firewall/raw/disable [find comment~"transit-loop"]
    /ip/firewall/connection/remove [find connection-mark=transit-conn]
    /ipv6/firewall/connection/remove [find connection-mark=transit-conn]
    /system/scheduler/remove [find name=transit-deadman]
    :log warning "[DEADMAN] Auto-reverted PBR transit loop after 10m without confirmation"
}
