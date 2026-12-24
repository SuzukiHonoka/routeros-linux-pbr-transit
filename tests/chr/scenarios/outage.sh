# shellcheck shell=bash disable=SC2016
# An ISP outage or pings from the internet must not matter; a dead box must
import "$REPO/tests/chr/raw-advanced.rsc"
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
ip link set v-server down
sleep 18
is "ISP outage for 18 s: loop stays on" "$(rules_disabled)" 0
ip link set v-server up
for target in 198.51.100.1 2001:db8:ffff::1; do on server timeout 20 ping -q -i 0.01 "$target" > /dev/null & done
sleep 20
is "100 pings per second from the WAN for 20 s: loop stays on" "$(rules_disabled)" 0
wait_loop on 40 "after the pings"
fault "box dead" 'ip link set v-transit down' 'ip link set v-transit up'
is "script errors logged" "$(ros ':put [:len [/log/find topics~"script" topics~"error"]]')" 0
