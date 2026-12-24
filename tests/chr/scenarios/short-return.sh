# shellcheck shell=bash
# routeros/05: only the start of each download visits the box
import "$REPO/routeros/01-transit-vlans.rsc"
transit_up
import "$REPO/routeros/02-pbr-loop-and-netwatch.rsc"
wait_loop on 40 "first start"
mkdir -p /tmp/www && head -c 200000 /dev/urandom > /tmp/www/file
on server python3 -m http.server --bind :: --directory /tmp/www 8080 > /dev/null 2>&1 &
sleep 1
for ipt in iptables ip6tables; do on transit "$ipt" -I FORWARD 1 -m conntrack --ctstate INVALID -m comment --comment invalid; done
download() { # label max-return-kB max-invalid; paced below the free CHR limit of 1 Mbps
    local ipt host returned invalid
    for ipt in iptables ip6tables; do
        host=198.51.100.2; [ $ipt = ip6tables ] && host='[2001:db8:ffff::2]'
        on transit $ipt -Z FORWARD
        on client curl -s --limit-rate 40k -m 20 -o /tmp/out "http://$host:8080/file"
        is "$1 $ipt: file intact" "$(cksum < /tmp/out)" "$(cksum < /tmp/www/file)"
        returned=$(on transit $ipt -nvxL FORWARD | awk '/ACCEPT.*eth0\.20 *eth0\.10/ { print int($2 / 1000) }')
        invalid=$(on transit $ipt -nvxL FORWARD | awk '/invalid/ { print $1 }')
        echo "       return traffic through the box: ${returned} kB, INVALID packets: ${invalid}"
        if [ "$returned" -gt "$2" ] || [ "$returned" -lt "$3" ]; then fail "$1 $ipt: return traffic outside $3-$2 kB"; fi
        if [ "$invalid" -gt "$4" ]; then fail "$1 $ipt: INVALID packets"; fi
    done
}
download "full loop" 250 200 0
import "$REPO/routeros/05-optional-short-return.rsc"
sleep 1.5
download "64 KB without be_liberal" 80 30 9999
on transit sysctl -qw net.netfilter.nf_conntrack_tcp_be_liberal=1
download "64 KB with be_liberal" 80 30 0
