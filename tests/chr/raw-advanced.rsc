# The two rules from MikroTik's advanced raw example that routeros/01-04 anchor on.
/ip/firewall/raw/add chain=prerouting action=accept in-interface=ether1 comment="lab: management"
/ip/firewall/raw/add chain=prerouting action=accept in-interface-list=LAN comment="defconf: accept everything else from LAN"
/ip/firewall/raw/add chain=prerouting action=accept in-interface-list=WAN comment="defconf: accept everything else from WAN"
/ip/firewall/raw/add chain=prerouting action=drop comment="defconf: drop the rest"
/ipv6/firewall/raw/add chain=prerouting action=accept in-interface-list=LAN comment="defconf: accept everything else from LAN"
/ipv6/firewall/raw/add chain=prerouting action=accept in-interface-list=WAN comment="defconf: accept everything else from WAN"
/ipv6/firewall/raw/add chain=prerouting action=drop comment="defconf: drop the rest"
