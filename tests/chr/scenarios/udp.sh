# shellcheck shell=bash
# No raw firewall at all (imports must not depend on it); optional UDP loop
import "$REPO/routeros/01-transit-vlans.rsc"
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
import "$REPO/routeros/04-optional-udp-loop.rsc"
sleep 6
is "04 imported with the box down: every loop rule stays off" "$(rules_disabled)" "$(rules_total)"
is "04 imported with the box down: UDP works directly" "$(udp)" "5 5"
transit_up
wait_loop on 40 "box started"
ros '/ip/firewall/mangle/remove [find comment~"UDP|udp"]; /ip/firewall/raw/remove [find comment~"UDP|udp"]; /ipv6/firewall/mangle/remove [find comment~"UDP|udp"]; /ipv6/firewall/raw/remove [find comment~"UDP|udp"]'
import "$REPO/routeros/04-optional-udp-loop.rsc"
wait_loop on 6 "04 imported with the box up"
count_forwarded
is "UDP works through the loop" "$(udp)" "5 5"
at_least "IPv4 UDP crossed the box" "$(forwarded iptables)" 10
at_least "IPv6 UDP crossed the box" "$(forwarded ip6tables)" 10
