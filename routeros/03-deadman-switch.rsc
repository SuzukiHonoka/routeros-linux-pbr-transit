# ==============================================================================
# Pre-Cutover 10-Minute Dead-Man's Switch (Layer 2 Failsafe)
# ==============================================================================
# Arm immediately before widening transit_clients to the entire LAN remotely.
# If you do not remove this scheduler entry within 10 minutes, RouterOS
# automatically disables the health monitor and all transit-loop rules.
#
# Disarm once verified:
#   /system/scheduler/remove [find name="transit-deadman"]
# ==============================================================================

/system/scheduler/add name=transit-deadman interval=10m policy=read,write,test,policy on-event={
    # Remove itself first, so nothing below can leave it running
    /system/scheduler/remove [find name="transit-deadman"]
    /system/scheduler/disable [find name="transit-monitor"]
    /tool/netwatch/disable [find name~"^transit-(health|path4|path6)\$"]
    /ip/firewall/mangle/disable [find comment~"transit-loop"]
    /ipv6/firewall/raw/disable [find comment~"transit-loop"]
    :delay 1s
    /ipv6/firewall/mangle/disable [find comment~"transit-loop"]
    /ip/firewall/raw/disable [find comment~"transit-loop"]
    :log warning "[DEADMAN] Auto-reverted PBR transit loop after 10m without confirmation"
}
