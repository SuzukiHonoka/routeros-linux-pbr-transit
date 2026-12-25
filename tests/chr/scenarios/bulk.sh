# shellcheck shell=bash
# A fast IPv6 download must survive the loop going off and on: conntrack must not lose its TCP window
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
on server python3 "$REPO/tests/chr/bulk-download.py" serve &
sleep 1
on client python3 "$REPO/tests/chr/bulk-download.py" fetch 80 > /tmp/fetch &
fetch_pid=$!
sleep 3
for round in 1 2; do
    kill "$(cat /tmp/healthz.pid)"
    wait_loop off 15 "round $round"
    transit_up
    wait_loop on 30 "round $round"
done
wait "$fetch_pid"
cat /tmp/fetch
is "download still running" "$(grep -c alive /tmp/fetch)" 1
is "IPv6 packets dropped as invalid" "$(ros ':put [/ipv6/firewall/filter/get [find chain=forward comment="defconf: drop invalid"] packets]')" 0
