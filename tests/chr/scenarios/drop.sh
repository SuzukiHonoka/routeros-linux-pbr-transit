# shellcheck shell=bash disable=SC2016
# Hardened raw rules present; FORWARD drops; one lost probe
import "$REPO/tests/chr/raw-advanced.rsc"
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
count_forwarded
is "web through the loop" "$(web)" "200 200"
at_least "IPv4 crossed the box" "$(forwarded iptables)" 8
at_least "IPv6 crossed the box" "$(forwarded ip6tables)" 8
fault "IPv4 DROP in FORWARD" 'on transit iptables -I FORWARD 1 -j DROP' 'on transit iptables -D FORWARD 1'
fault "IPv6 DROP in FORWARD" 'on transit ip6tables -I FORWARD 1 -j DROP' 'on transit ip6tables -D FORWARD 1'
on transit iptables -I INPUT -i eth0.10 -j DROP
on transit iptables -I FORWARD -j DROP
sleep 1.9
on transit iptables -D INPUT 1
on transit iptables -D FORWARD 1
for _ in 1 2 3 4 5 6 7 8 9; do [ "$(rules_disabled)" = 0 ] || { fail "one lost probe triggered failover"; break; }; sleep 1; done
pass "one lost probe was tolerated"
