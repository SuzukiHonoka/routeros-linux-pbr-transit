#!/usr/bin/env bash
# Remove the TPROXY rules while the Spaceship tunnel is dead; add them when it recovers.
# /api/ready answers 200 only after an authenticated round trip to the server.
# A process that hangs completely is restarted by systemd (WatchdogSec=).
set -uo pipefail

LIFECYCLE="${LIFECYCLE:-/usr/local/sbin/spaceship-tproxy.sh}"
READY_URL="${READY_URL:-http://127.0.0.1:19999/api/ready}"
INTERVAL="${INTERVAL:-5}"
FLAG="${FLAG:-/etc/spaceship-tproxy.disabled}"
bad=0
good=0

tunnel_ok() { curl -sf -m 3 -o /dev/null "$READY_URL"; }
loaded() { nft list table inet spaceship_tproxy > /dev/null 2>&1; }

while sleep "$INTERVAL"; do
    if tunnel_ok; then
        bad=0; good=$((good + 1))
        if [ "$good" -ge 3 ] && ! loaded && [ ! -e "$FLAG" ] && systemctl is-active --quiet spaceship; then
            echo "tunnel is up: adding TPROXY rules"
            "$LIFECYCLE" add || echo "add failed, will retry"
        fi
    else
        good=0; bad=$((bad + 1))
        if [ "$bad" -ge 3 ] && loaded; then
            echo "tunnel is down: removing TPROXY rules"
            "$LIFECYCLE" remove || echo "remove failed, will retry"
        fi
    fi
done
