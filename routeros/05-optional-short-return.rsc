# ==============================================================================
# Optional (off by default): loop only the start of each download
# ==============================================================================
# Return traffic visits the Linux box until a connection has carried 64 KB (both
# directions added together), then goes straight from WAN to the LAN client.
#
# Only for modules that act on the start of a connection, such as nf_preface.
# Do NOT use it with modules that inspect whole flows. Uploads still loop fully.
#
# FIRST, on the Linux box, or it will classify upload ACKs as INVALID:
#   sudo install -m 644 linux-transit/sysctl/98-pbr-transit-short-return.conf /etc/sysctl.d/
#   sudo sysctl --system
#
# Undo:
#   /ip/firewall/mangle/set [find comment="transit-loop: steer return TCP"] !connection-bytes
#   /ipv6/firewall/mangle/set [find comment="transit-loop: steer return TCP6"] !connection-bytes
# ==============================================================================

/ip/firewall/mangle/set [find comment="transit-loop: steer return TCP"] connection-bytes=0-65536
/ipv6/firewall/mangle/set [find comment="transit-loop: steer return TCP6"] connection-bytes=0-65536
