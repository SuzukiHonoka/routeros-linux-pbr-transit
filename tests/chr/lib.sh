# shellcheck shell=bash
# Helpers for the CHR scenarios. Sourced inside a lab container.
REPO=/repo
RUN=/tmp/pbr-lab
SSH_OPTS=(-i "$RUN/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
    -o ConnectTimeout=5 -o ControlMaster=auto -o ControlPath=/tmp/cm-%h -o ControlPersist=yes)
ROUTER=admin@172.31.255.2
failures=0

on() { local ns="$1"; shift; ip netns exec "$ns" "$@"; }
ros() { ssh -n "${SSH_OPTS[@]}" "$ROUTER" "$@" | tr -d '\r'; }
import() { # file: copy and import; fails the scenario if the import stops early
    local out
    scp -q "${SSH_OPTS[@]}" "$1" "$ROUTER:"
    out=$(ros "/import file-name=$(basename "$1")")
    if [[ $out == *"executed successfully"* ]]; then pass "import $(basename "$1")"; else fail "import $(basename "$1"): $out"; fi
}
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; failures=$((failures + 1)); }
is() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$3', got '$2'"; fi; }
at_least() { if [ "$2" -ge "$3" ]; then pass "$1"; else fail "$1: $2 is less than $3"; fi; }
finish() { echo "$failures failure(s)"; exit "$((failures > 0))"; }

boot() { # factory CHR -> lab baseline
    ssh-keygen -q -t ed25519 -N "" -f "$RUN/key"
    local first=(sshpass -p "" ssh -n -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3)
    for _ in $(seq 60); do "${first[@]}" "$ROUTER" ':put up' 2>/dev/null | grep -q up && break; sleep 1; done
    sshpass -p "" scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$RUN/key.pub" "$ROUTER:"
    "${first[@]}" "$ROUTER" '/user/ssh-keys/import public-key-file=key.pub user=admin' > /dev/null
    import "$REPO/tests/chr/base.rsc"
    for _ in $(seq 20); do on client ping -c1 -W1 198.51.100.2 > /dev/null && break; done
    on server python3 -m http.server --bind :: 80 > /tmp/http.log 2>&1 &
    on server python3 "$REPO/tests/chr/udp-echo.py" serve &
}
transit_up() { bash "$REPO/tests/chr/transit-ns.sh" "$REPO"; }

web() { # -> "200 200" when IPv4 and IPv6 both work
    local url
    for url in http://198.51.100.2/ 'http://[2001:db8:ffff::2]/'; do on client curl -s -o /dev/null -m 3 -w '%{http_code} ' "$url"; done | sed 's/ $//'
}
udp() { on client python3 "$REPO/tests/chr/udp-echo.py" probe; }
forwarded() { # packets forwarded by the transit box, excluding the ICMP path probe
    on transit "$1" -nvxL FORWARD | awk '/count-/ { n += $1 } END { print n + 0 }'
}
count_forwarded() { # start counting TCP+UDP on the transit box
    local ipt proto
    for ipt in iptables ip6tables; do for proto in tcp udp; do
        on transit "$ipt" -I FORWARD 1 -p "$proto" -m comment --comment "count-$proto"
    done; done
}
rules_disabled() { ros ':put ([:len [/ip/firewall/mangle/find comment~"transit-loop" disabled]] + [:len [/ip/firewall/raw/find comment~"transit-loop" disabled]] + [:len [/ipv6/firewall/mangle/find comment~"transit-loop" disabled]] + [:len [/ipv6/firewall/raw/find comment~"transit-loop" disabled]])'; }
rules_total() { ros ':put ([:len [/ip/firewall/mangle/find comment~"transit-loop"]] + [:len [/ip/firewall/raw/find comment~"transit-loop"]] + [:len [/ipv6/firewall/mangle/find comment~"transit-loop"]] + [:len [/ipv6/firewall/raw/find comment~"transit-loop"]])'; }
wait_loop() { # on|off max-seconds label
    local want=0 start=$SECONDS total
    total=$(rules_total)
    [ "$1" = off ] && want=$total
    while [ "$(rules_disabled)" != "$want" ]; do
        if [ $((SECONDS - start)) -gt "$2" ]; then fail "$3: loop not $1 within $2 s"; return; fi
        sleep 0.3
    done
    pass "$3: loop $1 after $((SECONDS - start)) s (limit $2)"
    [ "$1" = off ] || sleep 1.5   # RouterOS applies raw and mangle changes up to 1 s apart
}
fault() { # name inject restore
    eval "$2"
    wait_loop off 15 "$1"
    is "$1: traffic flows directly" "$(web)" "200 200"
    eval "$3"
    wait_loop on 30 "$1 fixed"
    is "$1 fixed: traffic flows" "$(web)" "200 200"
}
