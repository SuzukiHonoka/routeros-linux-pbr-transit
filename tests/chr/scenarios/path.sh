# shellcheck shell=bash disable=SC2016
# Missing route, blocked VLAN 20
import "$REPO/tests/chr/raw-advanced.rsc"
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
fault "no IPv6 default route in table 200" 'ip -n transit -6 route del default table 200' 'ip -n transit -6 route add default via fd10:beef:20::1 dev eth0.20 table 200'
nft add table bridge lab
nft 'add chain bridge lab block { type filter hook forward priority 0; }'
fault "VLAN 20 blocked" 'nft add rule bridge lab block ether type 8021q vlan id 20 drop' 'nft flush chain bridge lab block'
