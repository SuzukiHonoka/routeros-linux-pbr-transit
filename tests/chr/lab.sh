#!/usr/bin/env bash
# RouterOS CHR lab. Runs inside a privileged container (see tests/chr/README.md).
#   ether1 = management, ether2 = LAN bridge port, ether3 = WAN
# Namespaces: transit (Linux box), client (LAN host), server (WAN host).
set -euo pipefail

CHR_ZIP="${CHR_ZIP:-}"    # chr-<version>.img.zip, for a factory-fresh router
CHR_IMG="${CHR_IMG:-}"    # or a prepared raw image, which is copied and left unchanged
[ -n "${CHR_ZIP}${CHR_IMG}" ] || { echo "set CHR_ZIP or CHR_IMG" >&2; exit 2; }
RUN="${RUN:-/tmp/pbr-lab}"
mkdir -p "$RUN"

[ -d /sys/class/net/br-lan ] && { echo "lab already up"; exit 0; }

for br in br-mgmt br-lan br-wan; do
    ip link add "$br" type bridge
    ip link set "$br" up
done
sysctl -qw net.bridge.bridge-nf-call-iptables=0 net.bridge.bridge-nf-call-ip6tables=0 2>/dev/null || true
for t in mgmt lan wan; do
    ip tuntap add "tap-$t" mode tap
    ip link set "tap-$t" master "br-$t" up
done
ip addr add 172.31.255.1/24 dev br-mgmt
dnsmasq --interface=br-mgmt --bind-interfaces --port=0 --pid-file="$RUN/dnsmasq.pid" \
    --dhcp-leasefile="$RUN/leases" --dhcp-host=52:54:00:aa:00:01,172.31.255.2 \
    --dhcp-range=172.31.255.2,172.31.255.9,12h

add_ns() { # name bridge
    ip netns add "$1"
    ip link add "v-$1" type veth peer name eth0 netns "$1"
    ip link set "v-$1" master "$2" up
    ip -n "$1" link set lo up
    ip netns exec "$1" sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv6.conf.eth0.accept_dad=0
    ip -n "$1" link set eth0 up
}
add_ns transit br-lan
add_ns client br-lan
add_ns server br-wan
ip -n transit link set eth0 address 00:00:5e:00:53:02

# LAN client: the canary address from routeros/02
ip -n client addr add 192.168.88.249/24 dev eth0
ip -n client addr add 2001:db8:abcd::249/64 dev eth0 nodad
ip -n client route add default via 192.168.88.1
ip -n client -6 route add default via 2001:db8:abcd::1

# WAN server
ip -n server addr add 198.51.100.2/24 dev eth0
ip -n server addr add 2001:db8:ffff::2/64 dev eth0 nodad
ip -n server -6 route add 2001:db8:abcd::/48 via 2001:db8:ffff::1

if [ -n "$CHR_IMG" ]; then
    cp --sparse=always "$CHR_IMG" "$RUN/chr.img"
else
    python3 - "$CHR_ZIP" "$RUN/chr.img" <<'PY'
import shutil, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    name = [n for n in z.namelist() if n.endswith(".img")][0]
    with z.open(name) as src, open(sys.argv[2], "wb") as dst:
        shutil.copyfileobj(src, dst)
PY
fi
nic() { echo "-netdev tap,id=$1,ifname=tap-$1,script=no,downscript=no -device virtio-net-pci,netdev=$1,mac=$2"; }
# shellcheck disable=SC2046
qemu-system-x86_64 -name chr -machine q35,accel=kvm -cpu host -smp 2 -m 512 -display none -daemonize \
    -pidfile "$RUN/chr.pid" -serial "unix:$RUN/chr.serial,server=on,wait=off" \
    -drive "file=$RUN/chr.img,format=raw,if=virtio" \
    $(nic mgmt 52:54:00:aa:00:01) $(nic lan 52:54:00:aa:00:02) $(nic wan 52:54:00:aa:00:03)
echo "lab started; CHR management address 172.31.255.2"
