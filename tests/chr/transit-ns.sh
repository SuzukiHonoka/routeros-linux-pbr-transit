#!/usr/bin/env bash
# Configure the "transit" namespace the way netplan and transit-setup.sh do on a real box.
# Usage: transit-ns.sh <repo dir>
set -euo pipefail
REPO="$1"
NS="ip netns exec transit"
for id in 10 20; do
    [ -d "/sys/class/net/eth0.$id" ] || ip -n transit link add link eth0 name "eth0.$id" type vlan id "$id" 2>/dev/null || true
    $NS sysctl -qw "net.ipv6.conf.eth0/$id.accept_dad=0"
    ip -n transit link set "eth0.$id" up
    ip -n transit addr replace "10.254.$id.2/30" dev "eth0.$id"
    ip -n transit addr replace "fd10:beef:$id::2/64" dev "eth0.$id" nodad
done
ip -n transit addr replace 192.168.88.2/24 dev eth0
$NS sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 \
    net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.eth0/10.rp_filter=0 net.ipv4.conf.eth0/20.rp_filter=0
$NS bash "$REPO/linux-transit/scripts/transit-setup.sh"
HEALTHZ_MODULE_ENABLED_PATH="" $NS python3 "$REPO/linux-transit/scripts/healthz.py" >/tmp/healthz.log 2>&1 &
echo $! > /tmp/healthz.pid
