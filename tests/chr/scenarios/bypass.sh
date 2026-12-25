# shellcheck shell=bash disable=SC2016
# Dead-man switch and emergency bypass must finish while connections come and go
import "$REPO/tests/chr/raw-advanced.rsc"
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
churn() { on client bash -c 'for _ in $(seq 12); do (while :; do curl -s -o /dev/null -m1 http://198.51.100.2/; done) & done; sleep '"$1"'; kill $(jobs -p)' > /dev/null 2>&1 & churn_pid=$!; }
churn 20
sed 's/interval=10m/interval=3s/' "$REPO/routeros/03-deadman-switch.rsc" > /tmp/03-fast.rsc
import /tmp/03-fast.rsc
sleep 5
is "dead-man switch: all loop rules off" "$(rules_disabled)" "$(rules_total)"
is "dead-man switch removed itself" "$(ros ':put [:len [/system/scheduler/find name=transit-deadman]]')" 0
is "dead-man switch stopped the monitor" "$(ros ':put [/system/scheduler/get transit-monitor disabled]')" true
wait "$churn_pid"; sleep 1
ros '/tool/netwatch/enable [find name~"^transit-"]; /system/scheduler/enable transit-monitor'
wait_loop on 40 "re-enabled by hand"
# Bypass in the pause between the two halves of the enable order: nothing may be left on
ros '/ip/firewall/mangle/disable [find comment~"transit-loop"]; /ipv6/firewall/mangle/disable [find comment~"transit-loop"]; /ip/firewall/raw/disable [find comment~"transit-loop"]; /ipv6/firewall/raw/disable [find comment~"transit-loop"]'
scp -q "${SSH_OPTS[@]}" "$REPO/routeros/99-emergency-bypass.rsc" "$ROUTER:"
ros ':while ([:len [/ip/firewall/raw/find comment~"transit-loop" disabled]] > 0) do={ :delay 50ms }; :put ("mangle rules on at bypass: " . [:len [/ip/firewall/mangle/find comment~"transit-loop" !disabled]]); /import file-name=99-emergency-bypass.rsc'
sleep 3
is "bypass during the enable pause: all loop rules off" "$(rules_disabled)" "$(rules_total)"
ros '/tool/netwatch/enable [find name~"^transit-"]; /system/scheduler/enable transit-monitor'
wait_loop on 40 "re-enabled again"
churn 6
sleep 1
import "$REPO/routeros/99-emergency-bypass.rsc"
is "emergency bypass: all loop rules off" "$(rules_disabled)" "$(rules_total)"
wait "$churn_pid"
is "traffic flows directly" "$(web)" "200 200"
# The box dies while bypassed: turning the monitor back on must not trust old readings
ip link set v-transit down
ros '/tool/netwatch/enable [find name~"^transit-"]; /system/scheduler/enable transit-monitor'
for _ in $(seq 12); do [ "$(rules_disabled)" = "$(rules_total)" ] || { fail "loop enabled towards a dead box"; break; }; sleep 0.8; done
pass "re-enabled with a dead box: loop stays off"
