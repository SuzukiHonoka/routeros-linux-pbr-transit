#!/usr/bin/env bash
set -euo pipefail

# Interface names and transit gateways (override via env vars if needed)
VLAN_LAN="${VLAN_LAN:-eth0.10}"
VLAN_WAN="${VLAN_WAN:-eth0.20}"
HOST_LAN_V4="${HOST_LAN_V4:-10.254.10.2}"
HOST_WAN_V4="${HOST_WAN_V4:-10.254.20.2}"
GW_LAN_V4="${GW_LAN_V4:-10.254.10.1}"
GW_WAN_V4="${GW_WAN_V4:-10.254.20.1}"
SUBNET_LAN_V4="${SUBNET_LAN_V4:-10.254.10.0/30}"
SUBNET_WAN_V4="${SUBNET_WAN_V4:-10.254.20.0/30}"
HOST_LAN_V6="${HOST_LAN_V6:-fd10:beef:10::2}"
GW_LAN_V6="${GW_LAN_V6:-fd10:beef:10::1}"
GW_WAN_V6="${GW_WAN_V6:-fd10:beef:20::1}"
SUBNET_LAN_V6="${SUBNET_LAN_V6:-fd10:beef:10::/64}"
SUBNET_WAN_V6="${SUBNET_WAN_V6:-fd10:beef:20::/64}"
HEALTHZ_PORT="${HEALTHZ_PORT:-8099}"

# 0. Symmetric source-policy routing for host management on VLAN_LAN
#    Ensures SSH/healthz replies from HOST_LAN_V4/V6 always exit via VLAN_LAN
#    even if a secondary interface (e.g. Wi-Fi fallback) holds a LAN subnet route.
ip -N -4 rule show | grep -q "from ${HOST_LAN_V4} lookup 100" || ip -4 rule add pref 95 from "${HOST_LAN_V4}/32" lookup 100
ip -N -6 rule show | grep -q "from ${HOST_LAN_V6} lookup 100" || ip -6 rule add pref 95 from "${HOST_LAN_V6}/128" lookup 100

# 1. Idempotent numeric policy routing rules (isolated tables 100 & 200; main table stays untouched)
#    Use -N so named entries in /etc/iproute2/rt_tables never cause duplicate rules.
ip -N -4 rule show | grep -q "from all iif ${VLAN_LAN} lookup 200" || ip -4 rule add pref 100 iif "${VLAN_LAN}" lookup 200
ip -N -4 rule show | grep -q "from all iif ${VLAN_WAN} lookup 100" || ip -4 rule add pref 100 iif "${VLAN_WAN}" lookup 100
ip -N -6 rule show | grep -q "from all iif ${VLAN_LAN} lookup 200" || ip -6 rule add pref 100 iif "${VLAN_LAN}" lookup 200
ip -N -6 rule show | grep -q "from all iif ${VLAN_WAN} lookup 100" || ip -6 rule add pref 100 iif "${VLAN_WAN}" lookup 100

# 2. Ensure connected & default routes exist in tables 100 & 200 (safe against networkd startup races)
ip -4 route replace "${SUBNET_LAN_V4}" dev "${VLAN_LAN}" scope link src "${HOST_LAN_V4}" table 100
ip -4 route replace default via "${GW_LAN_V4}" dev "${VLAN_LAN}" table 100
ip -4 route replace "${SUBNET_WAN_V4}" dev "${VLAN_WAN}" scope link src "${HOST_WAN_V4}" table 200
ip -4 route replace default via "${GW_WAN_V4}" dev "${VLAN_WAN}" table 200
ip -6 route replace "${SUBNET_LAN_V6}" dev "${VLAN_LAN}" table 100
ip -6 route replace default via "${GW_LAN_V6}" dev "${VLAN_LAN}" table 100
ip -6 route replace "${SUBNET_WAN_V6}" dev "${VLAN_WAN}" table 200
ip -6 route replace default via "${GW_WAN_V6}" dev "${VLAN_WAN}" table 200

# 3. Allow transit forwarding between VLAN_LAN and VLAN_WAN (critical when Docker/firewall sets FORWARD DROP)
iptables  -C FORWARD -i "${VLAN_LAN}" -o "${VLAN_WAN}" -j ACCEPT 2>/dev/null || iptables  -I FORWARD 1 -i "${VLAN_LAN}" -o "${VLAN_WAN}" -j ACCEPT
iptables  -C FORWARD -i "${VLAN_WAN}" -o "${VLAN_LAN}" -j ACCEPT 2>/dev/null || iptables  -I FORWARD 1 -i "${VLAN_WAN}" -o "${VLAN_LAN}" -j ACCEPT
ip6tables -C FORWARD -i "${VLAN_LAN}" -o "${VLAN_WAN}" -j ACCEPT 2>/dev/null || ip6tables -I FORWARD 1 -i "${VLAN_LAN}" -o "${VLAN_WAN}" -j ACCEPT
ip6tables -C FORWARD -i "${VLAN_WAN}" -o "${VLAN_LAN}" -j ACCEPT 2>/dev/null || ip6tables -I FORWARD 1 -i "${VLAN_WAN}" -o "${VLAN_LAN}" -j ACCEPT

# 4. Allow RouterOS Netwatch health probes to HEALTHZ_PORT on VLAN_LAN
iptables  -C INPUT -i "${VLAN_LAN}" -s "${GW_LAN_V4}/32" -p tcp --dport "${HEALTHZ_PORT}" -j ACCEPT 2>/dev/null \
    || iptables -I INPUT 1 -i "${VLAN_LAN}" -s "${GW_LAN_V4}/32" -p tcp --dport "${HEALTHZ_PORT}" -j ACCEPT
