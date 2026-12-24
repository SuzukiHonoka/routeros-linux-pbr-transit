# shellcheck shell=bash
# Downloads in progress must survive failover and recovery
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
on server python3 "$REPO/tests/chr/slow-download.py" serve &
sleep 1
on client python3 "$REPO/tests/chr/slow-download.py" fetch > /tmp/fetch &
fetch_pid=$!
sleep 3
ip link set v-transit down
wait_loop off 15 "box dead"
sleep 4
ip link set v-transit up
wait_loop on 30 "box back"
wait "$fetch_pid"
cat /tmp/fetch
is "all downloads finished" "$(grep -c complete /tmp/fetch)" 6
