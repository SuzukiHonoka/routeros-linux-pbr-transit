#!/usr/bin/env bash
# Policy routing and firewall rules for the transit box. Safe to run repeatedly.
#   transit-setup.sh          add everything that is missing
#   transit-setup.sh remove   delete everything this script adds
# Override any variable in /etc/default/pbr-transit.
set -euo pipefail

VLAN_LAN="${VLAN_LAN:-eth0.10}"
VLAN_WAN="${VLAN_WAN:-eth0.20}"
HOST_LAN_V4="${HOST_LAN_V4:-10.254.10.2}"
HOST_WAN_V4="${HOST_WAN_V4:-10.254.20.2}"
GW_LAN_V4="${GW_LAN_V4:-10.254.10.1}"
GW_WAN_V4="${GW_WAN_V4:-10.254.20.1}"
SUBNET_LAN_V4="${SUBNET_LAN_V4:-10.254.10.0/30}"
SUBNET_WAN_V4="${SUBNET_WAN_V4:-10.254.20.0/30}"
HOST_LAN_V6="${HOST_LAN_V6:-fd10:beef:10::2}"
HOST_WAN_V6="${HOST_WAN_V6:-fd10:beef:20::2}"
GW_LAN_V6="${GW_LAN_V6:-fd10:beef:10::1}"
GW_WAN_V6="${GW_WAN_V6:-fd10:beef:20::1}"
SUBNET_LAN_V6="${SUBNET_LAN_V6:-fd10:beef:10::/64}"
SUBNET_WAN_V6="${SUBNET_WAN_V6:-fd10:beef:20::/64}"
HEALTHZ_PORT="${HEALTHZ_PORT:-8099}"
# Addresses the router pings through this box (routeros/02, "transit-path4/6").
PATH_PROBE_V4="${PATH_PROBE_V4:-10.254.30.1}"
PATH_PROBE_V6="${PATH_PROBE_V6:-fd10:beef:30::1}"

ACTION="${1:-add}"
case "$ACTION" in
    add | remove) ;;
    *) echo "usage: $0 [add|remove]" >&2; exit 2 ;;
esac

rule_exists() { # family selector(as printed by `ip -N rule`) table
    # Numeric (-N), so names in /etc/iproute2/rt_tables never cause duplicates.
    local line
    while read -r line; do
        case "$line " in *"$2 lookup $3 "*) return 0 ;; esac
    done <<< "$(ip -N "$1" rule show)"
    return 1
}

policy_rule() { # family pref "selector" printed-selector table
    local -a selector
    read -ra selector <<< "$3"
    if [ "$ACTION" = add ]; then
        rule_exists "$1" "$4" "$5" || ip "$1" rule add pref "$2" "${selector[@]}" lookup "$5"
    else
        while ip "$1" rule del pref "$2" "${selector[@]}" lookup "$5" 2>/dev/null; do :; done
    fi
}

route() { # family table route...
    local family="$1" table="$2"
    shift 2
    if [ "$ACTION" = add ]; then
        ip "$family" route replace "$@" table "$table"
    else
        while ip "$family" route del "$@" table "$table" 2>/dev/null; do :; done
    fi
}

fw() { # iptables|ip6tables table chain rule...
    local cmd="$1" table="$2" chain="$3"
    shift 3
    if [ "$ACTION" = add ]; then
        "$cmd" -w -t "$table" -C "$chain" "$@" 2>/dev/null || "$cmd" -w -t "$table" -I "$chain" 1 "$@"
    else
        while "$cmd" -w -t "$table" -D "$chain" "$@" 2>/dev/null; do :; done
    fi
}

# 1. Replies from this host's VLAN_LAN address always leave through VLAN_LAN, even
#    if another interface (e.g. Wi-Fi) holds a route to the LAN subnet.
policy_rule -4 95 "from ${HOST_LAN_V4}/32" "from ${HOST_LAN_V4}" 100
policy_rule -6 95 "from ${HOST_LAN_V6}/128" "from ${HOST_LAN_V6}" 100

# 2. Transit traffic uses isolated tables; the main table stays untouched.
for family in -4 -6; do
    policy_rule "$family" 100 "iif ${VLAN_LAN}" "from all iif ${VLAN_LAN}" 200
    policy_rule "$family" 100 "iif ${VLAN_WAN}" "from all iif ${VLAN_WAN}" 100
done

# 3. Routes in tables 100 and 200 (networkd may not have added them yet at boot).
#    Defaults are deleted before, and added after, the subnets they depend on.
if [ "$ACTION" = add ]; then steps="subnet default"; else steps="default subnet"; fi
for step in $steps; do
    if [ "$step" = subnet ]; then
        route -4 100 "$SUBNET_LAN_V4" dev "$VLAN_LAN" scope link src "$HOST_LAN_V4"
        route -4 200 "$SUBNET_WAN_V4" dev "$VLAN_WAN" scope link src "$HOST_WAN_V4"
        route -6 100 "$SUBNET_LAN_V6" dev "$VLAN_LAN"
        route -6 200 "$SUBNET_WAN_V6" dev "$VLAN_WAN"
    else
        route -4 100 default via "$GW_LAN_V4" dev "$VLAN_LAN"
        route -4 200 default via "$GW_WAN_V4" dev "$VLAN_WAN"
        route -6 100 default via "$GW_LAN_V6" dev "$VLAN_LAN"
        route -6 200 default via "$GW_WAN_V6" dev "$VLAN_WAN"
    fi
done

# 4. Rewrite the source of the router's path probe, and of nothing else. Without this
#    the probe would come back to the router with the router's own address as source
#    and match the conntrack entry of its first pass.
#    Before step 5: NAT is decided on the first packet, and a probe forwarded without this
#    rule loops, which keeps its conntrack entry alive and the rule unused for good.
fw iptables nat POSTROUTING -s "${GW_LAN_V4}/32" -d "${PATH_PROBE_V4}/32" -o "$VLAN_WAN" -j SNAT --to-source "$HOST_WAN_V4"
fw ip6tables nat POSTROUTING -s "${GW_LAN_V6}/128" -d "${PATH_PROBE_V6}/128" -o "$VLAN_WAN" -j SNAT --to-source "$HOST_WAN_V6"

# 5. Forward between the two VLANs (Docker and host firewalls often default to DROP).
for cmd in iptables ip6tables; do
    fw "$cmd" filter FORWARD -i "$VLAN_LAN" -o "$VLAN_WAN" -j ACCEPT
    fw "$cmd" filter FORWARD -i "$VLAN_WAN" -o "$VLAN_LAN" -j ACCEPT
done

# 6. Let the router reach the health endpoint.
fw iptables filter INPUT -i "$VLAN_LAN" -s "${GW_LAN_V4}/32" -p tcp --dport "$HEALTHZ_PORT" -j ACCEPT

# 7. Drop probe entries made before the rules above existed, e.g. with a FORWARD policy of ACCEPT.
if [ "$ACTION" = add ] && command -v conntrack > /dev/null; then
    conntrack -D -f ipv4 -s "$GW_LAN_V4" -d "$PATH_PROBE_V4" > /dev/null 2>&1 || true
    conntrack -D -f ipv6 -s "$GW_LAN_V6" -d "$PATH_PROBE_V6" > /dev/null 2>&1 || true
fi
