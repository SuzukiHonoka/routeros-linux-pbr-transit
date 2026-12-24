#!/usr/bin/env bash
# Integration test of the Linux side, using the repo's own scripts.
#
#   lan ── router ══ (one trunk, VLAN 10 + 20) ══ transit
#             └── wan
#
# "router" is a Linux namespace that stands in for RouterOS: raw notrack, policy
# routing, connection marks, masquerade and the path probe, as in routeros/01-02.
# Usage: sudo tests/integration/run.sh     (KEEP=1 leaves the namespaces up)
set -euo pipefail
cd "$(dirname "$0")/../.."
P="pbrt$$"
LAN="$P-lan" RTR="$P-rtr" BOX="$P-box" WAN="$P-wan"
WORK=$(mktemp -d)
failures=0

on() { local ns="$1"; shift; ip netns exec "$ns" "$@"; }
cleanup() {
    [ -n "${KEEP:-}" ] && return
    for ns in "$LAN" "$RTR" "$BOX" "$WAN"; do
        ip netns pids "$ns" 2>/dev/null | xargs -r kill 2>/dev/null || true
        ip netns del "$ns" 2>/dev/null || true
    done
    rm -rf "$WORK"
}
trap cleanup EXIT
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; failures=$((failures + 1)); }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
check_not() { local name="$1"; shift; if "$@"; then fail "$name"; else pass "$name"; fi; }

link() { # ns1 if1 ns2 if2
    ip link add "$2" netns "$1" type veth peer name "$4" netns "$3"
    ip -n "$1" link set "$2" up
    ip -n "$3" link set "$4" up
}
addr() { ip -n "$1" addr add "$3" dev "$2" nodad 2>/dev/null || ip -n "$1" addr add "$3" dev "$2"; }

for ns in "$LAN" "$RTR" "$BOX" "$WAN"; do
    # BOX_PID=1 uses the host's own namespace as the box, for modules that only work there
    if [ "$ns" = "$BOX" ] && [ -n "${BOX_PID:-}" ]; then
        ip netns attach "$ns" "$BOX_PID"
    else
        ip netns add "$ns"
    fi
    ip -n "$ns" link set lo up
    on "$ns" sysctl -qw net.ipv6.conf.default.accept_dad=0 net.ipv6.conf.all.accept_dad=0
done
link "$LAN" eth0 "$RTR" bridge
link "$WAN" eth0 "$RTR" wan
link "$BOX" eth0 "$RTR" trunk
for id in 10 20; do
    ip -n "$RTR" link add link trunk name "vlan$id" type vlan id "$id"
    ip -n "$BOX" link add link eth0 name "eth0.$id" type vlan id "$id"
    ip -n "$RTR" link set "vlan$id" up
    ip -n "$BOX" link set "eth0.$id" up
    addr "$RTR" "vlan$id" "10.254.$id.1/30"
    addr "$RTR" "vlan$id" "fd10:beef:$id::1/64"
    addr "$BOX" "eth0.$id" "10.254.$id.2/30"
    addr "$BOX" "eth0.$id" "fd10:beef:$id::2/64"
done
addr "$LAN" eth0 192.168.88.249/24
addr "$LAN" eth0 2001:db8:abcd::249/64
addr "$RTR" bridge 192.168.88.1/24
addr "$RTR" bridge 2001:db8:abcd::1/64
addr "$RTR" wan 198.51.100.1/24
addr "$RTR" wan 2001:db8:ffff::1/64
addr "$WAN" eth0 198.51.100.2/24
addr "$WAN" eth0 2001:db8:ffff::2/64
ip -n "$LAN" route add default via 192.168.88.1
ip -n "$LAN" -6 route add default via 2001:db8:abcd::1
ip -n "$WAN" -6 route add 2001:db8:abcd::/48 via 2001:db8:ffff::1

# --- router stand-in ---
on "$RTR" sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv4.conf.all.rp_filter=0 net.ipv6.conf.all.keep_addr_on_down=1
for i in bridge wan vlan10 vlan20; do on "$RTR" sysctl -qw "net.ipv4.conf.$i.rp_filter=0"; done
ip -n "$RTR" route add 10.254.30.1/32 via 10.254.10.2
ip -n "$RTR" -6 route add fd10:beef:30::1/128 via fd10:beef:10::2
for family in -4 -6; do
    if [ "$family" = -4 ]; then
        ipt=iptables out=10.254.10.2 in=10.254.20.2 lan=192.168.88.0/24 probe=10.254.30.1 self=10.254.20.1
    else
        ipt=ip6tables out=fd10:beef:10::2 in=fd10:beef:20::2 lan=2001:db8:abcd::/64 probe=fd10:beef:30::1 self=fd10:beef:20::1
    fi
    ip -n "$RTR" "$family" route add default via "$out" table 11
    ip -n "$RTR" "$family" route add default via "$in" table 12
    ip -n "$RTR" "$family" rule add fwmark 0x11 lookup 11
    ip -n "$RTR" "$family" rule add fwmark 0x12 lookup 12
    on "$RTR" $ipt -t raw -A PREROUTING -i bridge -p tcp ! -d "$lan" -j CT --notrack
    on "$RTR" $ipt -t raw -A PREROUTING -i vlan10 -p tcp -d "$lan" -j CT --notrack
    on "$RTR" $ipt -t mangle -A PREROUTING -i bridge -p tcp ! -d "$lan" -j MARK --set-mark 0x11
    on "$RTR" $ipt -t mangle -A PREROUTING -i vlan20 -p tcp -m conntrack --ctstate NEW -j CONNMARK --set-mark 1
    on "$RTR" $ipt -t mangle -A PREROUTING -i wan -p tcp -m connmark --mark 1 -j MARK --set-mark 0x12
    on "$RTR" $ipt -t nat -A PREROUTING -i vlan20 -d "$probe" -j DNAT --to-destination "$self"
done
on "$RTR" iptables -t nat -A POSTROUTING -o wan -j MASQUERADE

# --- transit box, configured by the repo's scripts ---
SETUP=linux-transit/scripts/transit-setup.sh
state() { for f in -4 -6; do ip -n "$BOX" "$f" rule; ip -n "$BOX" "$f" route show table all | grep -E 'table (100|200)' || true; done; on "$BOX" iptables-save | grep '^-A' || true; on "$BOX" ip6tables-save | grep '^-A' || true; }
on "$BOX" sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv4.conf.all.rp_filter=0 \
    net.ipv4.conf.eth0/10.rp_filter=0 net.ipv4.conf.eth0/20.rp_filter=0
state > "$WORK/before"
on "$BOX" bash "$SETUP"
state > "$WORK/once"
on "$BOX" bash "$SETUP"
state > "$WORK/twice"
check "transit-setup.sh run twice gives the same rules" diff "$WORK/once" "$WORK/twice"
on "$BOX" bash "$SETUP" remove
state > "$WORK/removed"
check "transit-setup.sh remove leaves nothing behind" diff "$WORK/before" "$WORK/removed"
on "$BOX" bash "$SETUP"

HEALTHZ_MODULE_ENABLED_PATH="" on "$BOX" python3 linux-transit/scripts/healthz.py 2> "$WORK/healthz.err" &
on "$WAN" python3 -m http.server --bind :: 80 > "$WORK/http.log" 2>&1 &
for _ in $(seq 50); do on "$RTR" curl -so /dev/null http://10.254.10.2:8099/ && on "$WAN" curl -so /dev/null http://127.0.0.1/ && break; sleep 0.1; done

health() { [ "$(on "$RTR" curl -s -o /dev/null -m 2 -w '%{http_code}' http://10.254.10.2:8099/healthz)" = 200 ]; }
path4() { on "$RTR" ping -q -c 3 -i 0.1 -W 1 10.254.30.1 > /dev/null; }
path6() { on "$RTR" ping -q -c 3 -i 0.1 -W 1 fd10:beef:30::1 > /dev/null; }
healthy() { health && path4 && path6; }
web4() { on "$LAN" curl -sf -m 3 -o /dev/null http://198.51.100.2/; }
web6() { on "$LAN" curl -sf -m 3 -o /dev/null 'http://[2001:db8:ffff::2]/'; }
packets() { on "$BOX" "$1" -nvxL FORWARD | awk '/ACCEPT/ { n += $1 } END { print n }'; }

# --- loop and NAT ---
check "all health signals are up" healthy
for family in 4 6; do
    ipt=iptables; [ "$family" = 6 ] && ipt=ip6tables
    before=$(packets $ipt)
    check "IPv$family web request works" "web$family"
    check "IPv$family request went through the box in both directions" [ $(($(packets $ipt) - before)) -ge 8 ]
done
check "server saw the NAT address (IPv4)" grep -q '198\.51\.100\.1 ' "$WORK/http.log"
check "server saw the client address (IPv6)" grep -q '2001:db8:abcd::249 ' "$WORK/http.log"

# --- faults from the health check gap: each must be visible to the router ---
# shellcheck disable=SC2016  # fault() evaluates its arguments
{
fault() { # name inject restore signal-that-must-fail
    eval "$2"
    check_not "$1: $4 reports the fault" "$4"
    eval "$3"
    check "$1: healthy again" healthy
}
fault "IPv4 DROP in FORWARD" 'on "$BOX" iptables -I FORWARD 1 -j DROP' 'on "$BOX" iptables -D FORWARD 1' path4
fault "IPv6 DROP in FORWARD" 'on "$BOX" ip6tables -I FORWARD 1 -j DROP' 'on "$BOX" ip6tables -D FORWARD 1' path6
fault "IPv4 default route missing in table 200" 'ip -n "$BOX" route del default table 200' 'on "$BOX" bash "$SETUP"' health
fault "IPv6 default route missing in table 200" 'ip -n "$BOX" -6 route del default table 200' 'on "$BOX" bash "$SETUP"' health
block20='tc -n "$RTR" qdisc add dev vlan20 clsact; for d in ingress egress; do tc -n "$RTR" filter add dev vlan20 $d matchall action drop; done'
fault "VLAN 20 blocked (IPv4)" "$block20" 'tc -n "$RTR" qdisc del dev vlan20 clsact' path4
fault "VLAN 20 blocked (IPv6)" "$block20" 'tc -n "$RTR" qdisc del dev vlan20 clsact' path6
}
ip -n "$RTR" link set wan down
check "ISP outage does not affect the health signals" healthy
ip -n "$RTR" link set wan up

# --- slow or rude health clients ---
on "$RTR" python3 -c 'import socket, time
c = [socket.create_connection(("10.254.10.2", 8099)) for _ in range(20)]; time.sleep(1.5)' &
sleep 0.5
check "20 idle connections do not block the probe" health
check "health endpoint wrote no traceback" [ ! -s "$WORK/healthz.err" ]

echo
[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all checks passed"
