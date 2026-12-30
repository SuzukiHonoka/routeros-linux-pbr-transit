#!/usr/bin/env bash
# TPROXY rules, policy routing and dnsmasq upstream for Spaceship. Safe to run repeatedly.
#   spaceship-tproxy.sh add      add everything; fails if Spaceship is not listening
#   spaceship-tproxy.sh remove   delete the TPROXY rules, switch dnsmasq to fallback DNS
#   spaceship-tproxy.sh reload   load new CN or client lists, only if the rules are active
#   spaceship-tproxy.sh disable  remove, and stay off (also after a reboot) while Spaceship runs on
#   spaceship-tproxy.sh enable   undo "disable", then add
#   spaceship-tproxy.sh purge    remove, plus everything "remove" leaves in place
#   spaceship-tproxy.sh dns-ports  open the DNS ports only, whether Spaceship runs or not
# Settings: /etc/default/spaceship-tproxy
set -uo pipefail

CONFIG="${CONFIG:-/etc/default/spaceship-tproxy}"
# shellcheck source=/dev/null
[ ! -r "$CONFIG" ] || . "$CONFIG"

VLAN_LAN="${VLAN_LAN:-eth0.10}"
TPROXY_PORT="${TPROXY_PORT:-12346}"
TPROXY_MARK="${TPROXY_MARK:-0x5352}"
REPLY_MARK="${REPLY_MARK:-0x5353}"
TPROXY_TABLE="${TPROXY_TABLE:-300}"
REPLY_TABLE="${REPLY_TABLE:-100}"          # owned by transit-setup.sh, only referenced here
CLIENTS_V4="${CLIENTS_V4:-}"               # empty = do not intercept this family
CLIENTS_V6="${CLIENTS_V6:-}"
EXCLUDE_V4="${EXCLUDE_V4:-}"               # never intercepted, whatever CLIENTS_* says
EXCLUDE_V6_HOSTS="${EXCLUDE_V6_HOSTS:-}"   # last 64 bits, because the prefix changes
PORTS="${PORTS:-}"                         # empty = all destination ports
BYPASS_UDP_SPORTS="${BYPASS_UDP_SPORTS:-}"   # services behind port forwards
SP_SERVER_IPS_V4="${SP_SERVER_IPS_V4:-}"
SP_SERVER_IPS_V6="${SP_SERVER_IPS_V6:-}"
SP_SERVER_DOMAIN="${SP_SERVER_DOMAIN:-}"
CN_SETS="${CN_SETS:-/var/lib/spaceship/cn-sets.nft}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:19999/api/health}"
MANAGE_DNSMASQ="${MANAGE_DNSMASQ:-no}"
DNSMASQ_SP_UPSTREAM="${DNSMASQ_SP_UPSTREAM:-127.0.0.1#5357}"
DNSMASQ_FALLBACK_DNS="${DNSMASQ_FALLBACK_DNS:-223.5.5.5 1.1.1.1}"
BOOTSTRAP_DNS="${BOOTSTRAP_DNS:-223.5.5.5}"
DNSMASQ_FILE="${DNSMASQ_FILE:-/etc/dnsmasq.d/10-spaceship-upstream.conf}"
DNSMASQ_APPLY="${DNSMASQ_APPLY:-/usr/local/sbin/spaceship-dnsmasq-apply.sh}"
# dnsmasq on another host: its address, allowed to reach listen_dns on this interface
DNS_CLIENT_V4="${DNS_CLIENT_V4:-}"
DNS_CLIENT_IFACE="${DNS_CLIENT_IFACE:-eth0}"
DNS_PORT="${DNS_PORT:-5357}"
# Clients of the dnsmasq on this box (port 53)
DNSMASQ_CLIENTS_V4="${DNSMASQ_CLIENTS_V4:-}"
DNSMASQ_CLIENTS_V6="${DNSMASQ_CLIENTS_V6:-}"
FLAG="${FLAG:-/etc/spaceship-tproxy.disabled}"

TABLE=spaceship_tproxy

log() { echo "spaceship-tproxy: $*" >&2; }
die() { log "$*"; exit 1; }
loaded() { nft list table inet "$TABLE" > /dev/null 2>&1; }

fw() { # add|del iptables|ip6tables INPUT-rule...
    local action="$1" cmd="$2"
    shift 2
    if [ "$action" = add ]; then
        "$cmd" -w -t filter -C INPUT "$@" 2> /dev/null || "$cmd" -w -t filter -I INPUT 1 "$@"
    else
        while "$cmd" -w -t filter -D INPUT "$@" 2> /dev/null; do :; done
    fi
}
mark_input() { # add|del: tproxied packets are delivered locally, so they pass INPUT
    local cmd rc=0
    for cmd in iptables ip6tables; do
        fw "$1" "$cmd" -i "$VLAN_LAN" -m mark --mark "$TPROXY_MARK/0xffffffff" -j ACCEPT || rc=1
    done
    return "$rc"
}
dns_input() { # add|del
    local proto rc=0
    for proto in udp tcp; do
        [ -z "$DNS_CLIENT_V4" ] || fw "$1" iptables -i "$DNS_CLIENT_IFACE" -s "$DNS_CLIENT_V4" -p "$proto" --dport "$DNS_PORT" -j ACCEPT || rc=1
        [ -z "$DNSMASQ_CLIENTS_V4" ] || fw "$1" iptables -i "$DNS_CLIENT_IFACE" -s "$DNSMASQ_CLIENTS_V4" -p "$proto" --dport 53 -j ACCEPT || rc=1
        [ -z "$DNSMASQ_CLIENTS_V6" ] || fw "$1" ip6tables -i "$DNS_CLIENT_IFACE" -s "$DNSMASQ_CLIENTS_V6" -p "$proto" --dport 53 -j ACCEPT || rc=1
    done
    return "$rc"
}

rule() { # family pref table selector...
    local family="$1" pref="$2" table="$3"
    shift 3
    # networkd normally owns these rules; add them only if they are missing
    grep -qE "lookup $table( |\$)" <<< "$(ip -N "$family" rule show pref "$pref")" ||
        ip "$family" rule add pref "$pref" "$@" lookup "$table"
}
routing() {
    ip -4 route replace local 0.0.0.0/0 dev lo table "$TPROXY_TABLE" || return 1
    ip -6 route replace local ::/0 dev lo table "$TPROXY_TABLE" || return 1
    local family
    for family in -4 -6; do
        rule "$family" 90 "$TPROXY_TABLE" iif "$VLAN_LAN" fwmark "$TPROXY_MARK/0xffffffff" || return 1
        rule "$family" 94 "$REPLY_TABLE" fwmark "$REPLY_MARK/0xffffffff" || return 1
    done
}

# systemd runs "add" only after READY=1; this protects calls by hand
ready() {
    curl -sf -m 1 -o /dev/null "$HEALTH_URL" &&
        [ -n "$(ss -Hlnt "sport = :$TPROXY_PORT")" ] && [ -n "$(ss -Hlnu "sport = :$TPROXY_PORT")" ]
}

elements() { [ -z "${1//[, ]/}" ] || echo "elements = { $1 }"; } # nft rejects an empty list

# A host excluded for one family only still uses the tunnel over the other
warn_exclusions() { # clients-name clients exclude-name exclude
    local client
    [ -z "${4//[, ]/}" ] || return 0
    for client in ${2//,/ }; do
        case "$client" in
            */32 | */128) ;;
            */* | *-*)
                log "WARNING: $1 covers a range but $3 is empty: every host in it uses the tunnel"
                return 0
                ;;
        esac
    done
}

exclude_rules() {
    local host
    [ -z "${EXCLUDE_V4//[, ]/}" ] || echo "ip saddr { $EXCLUDE_V4 } return"
    for host in ${EXCLUDE_V6_HOSTS//,/ }; do
        echo "        ip6 saddr & ::ffff:ffff:ffff:ffff == $host return"
    done
}

ruleset() {
    # Shell variables are expanded here; \$CN_V4 and \$CN_V6 belong to nft.
    cat << EOF
include "$CN_SETS"

# Replace a loaded copy in the same transaction
table inet $TABLE
delete table inet $TABLE

table inet $TABLE {
    set clients_v4 { type ipv4_addr; flags interval; auto-merge; $(elements "$CLIENTS_V4")
    }
    set clients_v6 { type ipv6_addr; flags interval; auto-merge; $(elements "$CLIENTS_V6")
    }
    set bypass_v4 {
        type ipv4_addr; flags interval; auto-merge
        elements = {
            0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
            169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3${SP_SERVER_IPS_V4:+, $SP_SERVER_IPS_V4}
        }
    }
    set bypass_v6 {
        type ipv6_addr; flags interval; auto-merge
        elements = {
            ::/128, ::1/128, ::ffff:0:0/96, fc00::/7, fe80::/10, ff00::/8${SP_SERVER_IPS_V6:+, $SP_SERVER_IPS_V6}
        }
    }
    set cn_v4 { type ipv4_addr; flags interval; auto-merge; elements = \$CN_V4
    }
    set cn_v6 { type ipv6_addr; flags interval; auto-merge; elements = \$CN_V6
    }

    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;

        iifname != "$VLAN_LAN" return
        meta l4proto != { tcp, udp } return

        # 0. Hosts that must never use the tunnel. First, so that no later rule can win.
        $(exclude_rules)

        # 1. Packets of open TPROXY connections and UDP reply sockets (not the listener)
        socket transparent 1 socket wildcard 0 meta mark set $TPROXY_MARK accept

        # 2. Never hijack replies to inbound port forwards, which started on the WAN side
        ct direction reply return

        # 3. Only the configured clients
        meta nfproto ipv4 ip saddr != @clients_v4 return
        meta nfproto ipv6 ip6 saddr != @clients_v6 return

        # 4. Local, non-public and CN destinations stay on the transit path
        fib daddr type { local, broadcast, multicast } return
        ip daddr @bypass_v4 return
        ip6 daddr @bypass_v6 return
        ip daddr @cn_v4 return
        ip6 daddr @cn_v6 return

        # 5. Optional limits
        $([ -z "$PORTS" ] || echo "th dport != { $PORTS } return")
        $([ -z "$BYPASS_UDP_SPORTS" ] || echo "udp sport { $BYPASS_UDP_SPORTS } return")

        # 6. TCP: only connections whose SYN was intercepted. Leaves alone those that were open
        #    before, and replies to inbound connections that did not come through this box.
        #    Those have no conntrack entry, and then "ct mark !=" does not match either: test
        #    for the mark and drop out of the chain without it.
        tcp flags & (syn | ack) != syn ct mark $TPROXY_MARK goto intercept
        tcp flags & (syn | ack) != syn return

        # 7. Everything else goes to Spaceship
        goto intercept
    }

    chain intercept {
        meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to :$TPROXY_PORT meta mark set $TPROXY_MARK ct mark set $TPROXY_MARK accept
        meta nfproto ipv6 meta l4proto { tcp, udp } tproxy ip6 to :$TPROXY_PORT meta mark set $TPROXY_MARK ct mark set $TPROXY_MARK accept
    }

    chain output {
        type route hook output priority mangle; policy accept;

        # Replies to clients carry the remote address as source: send them back out $VLAN_LAN.
        # Spaceship's own tunnel and DNS sockets have a local source and stay on main.
        meta nfproto ipv4 meta l4proto { tcp, udp } ip saddr != 0.0.0.0 fib saddr type != { local, broadcast, multicast, anycast } meta mark set $REPLY_MARK
        meta nfproto ipv6 meta l4proto { tcp, udp } ip6 saddr != :: fib saddr type != { local, broadcast, multicast, anycast } meta mark set $REPLY_MARK
    }
}
EOF
}
load_rules() { ruleset | nft -f -; }

dnsmasq_upstream() { # spaceship|fallback. Never fatal: DNS trouble must not undo routing.
    local tmp server
    tmp=$(mktemp) || return 0
    {
        echo "# Written by spaceship-tproxy.sh ($1). Do not edit."
        echo "no-resolv"
        echo "edns-packet-max=1232"
        # The tunnel server's own name must never depend on the tunnel
        [ -z "$SP_SERVER_DOMAIN" ] || echo "server=/$SP_SERVER_DOMAIN/$BOOTSTRAP_DNS"
        if [ "$1" = spaceship ]; then
            echo "server=$DNSMASQ_SP_UPSTREAM"
        else
            for server in $DNSMASQ_FALLBACK_DNS; do echo "server=$server"; done
        fi
    } > "$tmp"
    "$DNSMASQ_APPLY" "$tmp" "$DNSMASQ_FILE" || log "WARNING: dnsmasq upstream not switched to $1"
    rm -f "$tmp"
}

remove() {
    if loaded; then nft delete table inet "$TABLE" || log "WARNING: could not delete the nft table"; fi
    mark_input del
    ! loaded
}
dnsmasq_fallback() {
    # Also when MANAGE_DNSMASQ was switched off while the file still points at Spaceship
    if [ "$MANAGE_DNSMASQ" = yes ] || [ -e "$DNSMASQ_FILE" ]; then dnsmasq_upstream fallback; fi
}

case "${1:-}" in add | remove | reload | enable | disable | purge | dns-ports) ;; *) echo "usage: $0 add|remove|reload|enable|disable|purge|dns-ports" >&2; exit 2 ;; esac

# systemd, the watchdog and the list updater may call this at the same time
exec 9> "${LOCK:-/run/spaceship-tproxy.lock}" || die "cannot open the lock file"
flock -w 60 9 || die "another run holds the lock"

case "$1" in
    dns-ports)
        # Never fatal: this runs before Spaceship starts
        dns_input add || log "WARNING: could not open the DNS ports"
        ;;
    add | enable)
        dns_input add || log "WARNING: could not open the DNS ports"
        if [ "$1" = enable ]; then rm -f "$FLAG"; fi
        if [ -e "$FLAG" ]; then log "switched off by $FLAG, nothing added"; exit 0; fi
        ready || die "Spaceship is not ready on port $TPROXY_PORT, nothing added"
        routing || die "could not set up policy routing"
        mark_input add || die "could not add the INPUT rules"
        # Last, so nothing is redirected before the path is complete
        load_rules || die "could not load the nft rules"
        warn_exclusions CLIENTS_V4 "$CLIENTS_V4" EXCLUDE_V4 "$EXCLUDE_V4"
        warn_exclusions CLIENTS_V6 "$CLIENTS_V6" EXCLUDE_V6_HOSTS "$EXCLUDE_V6_HOSTS"
        [ "$MANAGE_DNSMASQ" != yes ] || dnsmasq_upstream spaceship
        log "TPROXY rules active"
        ;;
    remove)
        remove
        result=$?
        # Even if the rules could not be deleted: Spaceship may be gone
        dnsmasq_fallback
        [ "$result" = 0 ] || die "the nft table is still loaded"
        log "TPROXY rules removed"
        ;;
    disable)
        touch "$FLAG" || die "cannot create $FLAG"
        remove
        result=$?
        # Keep the file, or dnsmasq may be left without any upstream. "purge" deletes it.
        dnsmasq_fallback
        [ "$result" = 0 ] || die "the nft table is still loaded"
        log "TPROXY switched off"
        ;;
    reload)
        loaded || { log "rules are not active, nothing to reload"; exit 0; }
        load_rules || die "could not load the nft rules, the old ones stay active"
        log "TPROXY rules reloaded"
        ;;
    purge)
        ! systemctl is-active --quiet spaceship 2> /dev/null || die "stop spaceship.service first"
        remove || die "the nft table is still loaded"
        dns_input del
        for family in -4 -6; do
            ip "$family" route flush table "$TPROXY_TABLE" 2> /dev/null
            while ip "$family" rule del pref 90 lookup "$TPROXY_TABLE" 2> /dev/null; do :; done
            while ip "$family" rule del pref 94 lookup "$REPLY_TABLE" 2> /dev/null; do :; done
        done
        if [ -e "$DNSMASQ_FILE" ]; then "$DNSMASQ_APPLY" --delete "$DNSMASQ_FILE" || log "WARNING: dnsmasq still uses $DNSMASQ_FILE"; fi
        log "purged"
        ;;
esac
