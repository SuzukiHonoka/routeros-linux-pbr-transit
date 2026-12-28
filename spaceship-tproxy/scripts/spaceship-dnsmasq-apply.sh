#!/usr/bin/env bash
# Install or delete one dnsmasq drop-in, test the result, restart dnsmasq.
# Puts the previous state back if the test or the restart fails.
#   spaceship-dnsmasq-apply.sh <new-file> <drop-in>
#   spaceship-dnsmasq-apply.sh --delete <drop-in>
# A restart is needed: SIGHUP ("systemctl reload") does not read drop-ins again.
set -uo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <new-file>|--delete <drop-in>" >&2; exit 2; }
new="$1"
dest="$2"
log() { echo "dnsmasq-apply: $*" >&2; }

# Debian passes this directory on the command line, so a plain "dnsmasq --test" skips it.
check() { dnsmasq --test --conf-dir="$(dirname "$dest"),.dpkg-dist,.dpkg-old,.dpkg-new" 2>&1; }
# systemd refuses more than 5 starts in 10 s, which would leave DNS down when Spaceship
# crashes repeatedly. The config is tested first, so clearing that counter is safe.
restart() {
    systemctl reset-failed dnsmasq 2> /dev/null
    timeout 30 systemctl restart dnsmasq
}

exec 8> "${LOCK_DNSMASQ:-/run/spaceship-dnsmasq.lock}" || exit 1
flock -w 60 8 || { log "another run holds the lock"; exit 1; }

if [ "$new" = --delete ]; then
    [ -e "$dest" ] || exit 0
elif cmp -s "$new" "$dest"; then
    exit 0
fi

# The backup stays outside the drop-in directory, or dnsmasq would read it
backup=$(mktemp) || exit 1
trap 'rm -f "$backup"' EXIT
had_old=no
if [ -e "$dest" ]; then
    cp "$dest" "$backup" || exit 1
    had_old=yes
fi
put_back() {
    if [ "$had_old" = yes ]; then install -m 644 "$backup" "$dest"; else rm -f "$dest"; fi
}

if [ "$new" = --delete ]; then rm -f "$dest"; else install -m 644 "$new" "$dest"; fi || { put_back; exit 1; }

if ! out=$(check); then
    log "config test failed, previous file restored: ${out//$'\n'/ }"
    put_back
    exit 1
fi
if ! restart; then
    case "$(systemctl is-system-running 2> /dev/null)" in
        stopping) log "system is shutting down, $dest is used at the next boot"; exit 0 ;;
    esac
    log "restart failed, previous file restored"
    put_back
    restart || log "dnsmasq does not start with the previous file either"
    exit 1
fi
log "applied $dest"
