# Lab baseline: a minimal router that resembles defconf plus the hardened raw rules.
/interface/bridge/add name=bridge auto-mac=no admin-mac=52:54:00:AA:00:02
/interface/bridge/port/add bridge=bridge interface=ether2
/interface/list/add name=LAN
/interface/list/add name=WAN
/interface/list/member/add list=LAN interface=bridge
/interface/list/member/add list=WAN interface=ether3
/ip/address/add address=192.168.88.1/24 interface=bridge
/ip/address/add address=198.51.100.1/24 interface=ether3
/ipv6/address/add address=2001:db8:abcd::1/64 interface=bridge advertise=no
/ipv6/address/add address=2001:db8:ffff::1/64 interface=ether3 advertise=no
/ip/firewall/filter/add chain=input action=accept connection-state=established,related,untracked comment="defconf: accept established,related,untracked"
/ip/firewall/filter/add chain=input action=accept in-interface=ether1 comment="lab: management"
/ip/firewall/filter/add chain=input action=drop connection-state=invalid comment="defconf: drop invalid"
/ip/firewall/filter/add chain=input action=accept protocol=icmp comment="defconf: accept ICMP"
/ip/firewall/filter/add chain=input action=drop in-interface-list=!LAN comment="defconf: drop all not coming from LAN"
/ip/firewall/filter/add chain=forward action=fasttrack-connection connection-state=established,related comment="defconf: fasttrack"
/ip/firewall/filter/add chain=forward action=accept connection-state=established,related,untracked comment="defconf: accept established,related, untracked"
/ip/firewall/filter/add chain=forward action=drop connection-state=invalid comment="defconf: drop invalid"
/ip/firewall/filter/add chain=forward action=drop connection-state=new connection-nat-state=!dstnat in-interface-list=WAN comment="defconf: drop all from WAN not DSTNATed"
/ip/firewall/nat/add chain=srcnat action=masquerade out-interface-list=WAN comment="defconf: masquerade"
/ipv6/firewall/filter/add chain=input action=accept connection-state=established,related,untracked comment="defconf: accept established,related,untracked"
/ipv6/firewall/filter/add chain=input action=drop connection-state=invalid comment="defconf: drop invalid"
/ipv6/firewall/filter/add chain=input action=accept protocol=icmpv6 comment="defconf: accept ICMPv6"
/ipv6/firewall/filter/add chain=input action=drop in-interface-list=!LAN comment="defconf: drop everything else not coming from LAN"
/ipv6/firewall/filter/add chain=forward action=fasttrack-connection connection-state=established,related comment="defconf: fasttrack6"
/ipv6/firewall/filter/add chain=forward action=accept connection-state=established,related,untracked comment="defconf: accept established,related,untracked"
/ipv6/firewall/filter/add chain=forward action=drop connection-state=invalid comment="defconf: drop invalid"
/ipv6/firewall/filter/add chain=forward action=accept protocol=icmpv6 comment="defconf: accept ICMPv6"
/ipv6/firewall/filter/add chain=forward action=drop in-interface-list=!LAN comment="defconf: drop everything else not coming from LAN"
