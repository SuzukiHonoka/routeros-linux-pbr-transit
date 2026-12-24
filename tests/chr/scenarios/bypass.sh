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
