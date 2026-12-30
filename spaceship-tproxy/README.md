# Optional: Foreign Traffic Through a Spaceship Tunnel (TPROXY)

An add-on for the transit box. It sends the LAN's **foreign TCP and UDP traffic (IPv4 and IPv6)** into a [Spaceship](https://github.com/SuzukiHonoka/spaceship) tunnel with TPROXY. **CN traffic stays on the normal path** (`eth0.20`, and your Netfilter module if you use one). Only the box runs Spaceship: LAN devices need no app and no proxy setting, and the router needs no change beyond the loop itself.

| Traffic from the LAN | Path |
|---|---|
| CN addresses | unchanged: `eth0.10` → `eth0.20` → router → WAN |
| Foreign TCP and UDP of the configured clients | `eth0.10` → TPROXY → Spaceship → tunnel, leaving from the box's own address on `eth0` |
| Replies to inbound port forwards | unchanged |
| Hosts in `EXCLUDE_*` | unchanged, always |
| Ports the router keeps out of the loop (DNS, NTP, ...) | never reach the box |

If Spaceship stops or its tunnel dies, only the TPROXY rules are removed: foreign traffic then goes direct, and the transit loop is not affected.

## How it works

- `table inet spaceship_tproxy` marks matching packets `0x5352`; `pref 90` sends them to table 300, which delivers them locally to Spaceship on port 12346. Replies carry the remote address as source, get mark `0x5353`, and `pref 94` sends them back out through table 100. Tables 100 and 200 are only used, never changed.
- `spaceship.service` adds the rules once all listeners are bound and removes them whenever the process ends, also after a crash.
- `spaceship-watchdog.service` covers a tunnel that is dead while the process still runs. It asks `/api/ready` every 5 s, removes the rules after 3 failures and adds them after 3 successes.
- The policy rules live in a `systemd-networkd` drop-in, so `netplan apply` keeps them.
- CN addresses come from APNIC and are updated weekly. A list that looks wrong is rejected and the old one stays.

## Before you start

- The base loop is live and `healthz` returns 200. For UDP (QUIC), `routeros/04-optional-udp-loop.rsc` must be imported too; without it only TCP is tunneled.
- The box's own MAC is exempt from the loop (`routeros/02`). Otherwise the tunnel itself would be looped.
- Spaceship built from commit `cc0a02c` or later. **Release v2.3.2 is too old**: it has neither `listen_tproxy` nor `/api/ready`.
- The kernel has the TPROXY modules, and these tools are installed: `nft`, `curl`, `jq`, `flock`, `conntrack`.
  ```bash
  sudo modprobe -a nf_tproxy_ipv4 nf_tproxy_ipv6 nft_tproxy nft_socket
  ```
- LAN clients get usable DNS answers. A forged answer cannot be repaired by the tunnel; see [DNS](#dns).

## 1. Install (no effect on LAN traffic)

`/etc/spaceship-tproxy.disabled` keeps TPROXY off until you enable it.

```bash
cd spaceship-tproxy
sudo touch /etc/spaceship-tproxy.disabled
sudo useradd --system --no-create-home --shell /usr/sbin/nologin spaceship
sudo install -d -m 755 /opt/spaceship /var/lib/spaceship
sudo install -m 755 <PATH_TO_SPACESHIP_BINARY> /opt/spaceship/spaceship
sudo install -m 640 -g spaceship config.example.json /opt/spaceship/config.json   # then edit: server, uuid

sudo install -m 755 scripts/*.sh /usr/local/sbin/
sudo install -m 644 systemd/* /etc/systemd/system/
sudo install -m 644 default/spaceship-tproxy default/spaceship-update-lists /etc/default/   # then edit: exclusions, server
sudo install -m 644 modules-load/spaceship-tproxy.conf /etc/modules-load.d/
sudo install -D -m 644 -t /etc/systemd/network/10-netplan-eth0.10.network.d networkd/10-netplan-eth0.10.network.d/20-spaceship-tproxy.conf
sudo networkctl reload

sudo /usr/local/sbin/spaceship-update-lists.sh      # must end with "address lists installed"
sudo systemctl daemon-reload
sudo systemctl enable --now spaceship spaceship-watchdog spaceship-update-lists.timer
```

Points to check in `config.json`:

- `dns` must be a plain resolver **outside** the tunnel, given as an IP address, or Spaceship cannot find its own server.
- Set `block_ipv6_dns` to `true` if your server has no IPv6. Otherwise clients get addresses that do not work.

Verify:

```bash
curl -s http://127.0.0.1:19999/api/ready                       # "ready":true
ip -N rule show; ip -N -6 rule show                            # pref 90, 94, 95 and 100 in both
sudo nft list tables | grep -c spaceship                       # 0: still off
curl -s -o /dev/null -w '%{http_code}\n' http://10.254.10.2:8099/healthz   # 200
```

## 2. Try one device

Set `CLIENTS_V4` and `CLIENTS_V6` in `/etc/default/spaceship-tproxy` to one device. For IPv6 use the address it really sends from, usually a temporary one that changes about daily. Then enable, with an automatic switch-off in case something goes wrong:

```bash
sudo systemd-run --unit=spaceship-deadman --on-active=10min /usr/local/sbin/spaceship-tproxy.sh disable
sudo /usr/local/sbin/spaceship-tproxy.sh enable
```

From the device, over IPv4 and IPv6: a foreign site shows the server's country (`https://www.cloudflare.com/cdn-cgi/trace`), a CN site still works. On the box:

```bash
curl -s http://127.0.0.1:19999/api/connections | jq '.active[] | {network, inbound, target}'   # foreign only
curl -s http://127.0.0.1:19999/api/stats | jq .tproxy
```

Everything works? `sudo systemctl stop spaceship-deadman.timer`. The switch-off turns TPROXY off completely, not back to an earlier client list.

## 3. The whole LAN

1. Fill `EXCLUDE_V4` and `EXCLUDE_V6_HOSTS` first, and read [Exclusions](#exclusions).
2. Set `CLIENTS_V4="192.168.88.0/24"` and `CLIENTS_V6="2000::/3"`.
3. Arm the switch-off as above, then replace the rules in one step:
   ```bash
   sudo /usr/local/sbin/spaceship-tproxy.sh enable
   ```
4. No excluded host may show up here (IPv6: search for the last half of its address):
   ```bash
   sudo conntrack -L -m 0x5352 2>/dev/null | grep 'src=<EXCLUDED_IPV4> '
   sudo conntrack -L -f ipv6 -m 0x5352 2>/dev/null | grep '<EXCLUDED_IPV6_LAST_HALF> '
   ```
5. Test phones, TVs, and port forwards from outside. Then stop the timer.
6. At a busy time, `tcp_limit_reached` and `udp_sessions_evicted` in `/api/stats` must stay 0. If not, raise `max_connections` or `max_udp_sessions` in `config.json` and watch memory.

## Turn it off

| What | Command |
|---|---|
| TPROXY off, also after a reboot; Spaceship keeps running | `sudo spaceship-tproxy.sh disable` |
| On again | `sudo spaceship-tproxy.sh enable` |
| If the script fails | `sudo systemctl stop spaceship-watchdog; sudo nft delete table inet spaceship_tproxy` |

Uninstall:

```bash
sudo systemctl disable --now spaceship-update-lists.timer spaceship-watchdog spaceship
sudo rm -f /etc/systemd/network/10-netplan-eth0.10.network.d/20-spaceship-tproxy.conf
sudo networkctl reload
sudo /usr/local/sbin/spaceship-tproxy.sh purge
sudo rm -f /etc/systemd/system/spaceship{,-watchdog,-update-lists}.service /etc/systemd/system/spaceship-update-lists.timer \
    /etc/modules-load.d/spaceship-tproxy.conf /etc/default/spaceship-{tproxy,update-lists} /etc/spaceship-tproxy.disabled \
    /usr/local/sbin/spaceship-{tproxy,watchdog,update-lists,dnsmasq-apply}.sh
sudo rm -rf /var/lib/spaceship
sudo systemctl daemon-reload
```

## DNS

TPROXY works on addresses, so DNS decides whether it works at all. The router keeps port 53 out of the loop, and plain DNS to a foreign resolver may be forged on the way. Two setups:

- **Your own split DNS** (tested live): CN names go to a CN resolver, foreign names to a resolver reached through a tunnel. Leave `MANAGE_DNSMASQ=no`.
- **`dnsmasq` on this box** (tested in VMs only). Foreign names go to Spaceship's `listen_dns`, and to `DNSMASQ_FALLBACK_DNS` while the tunnel is down or TPROXY is disabled. Needs `dnsmasq` 2.86 or later.
  1. Back up `/etc/dnsmasq.conf` and `/etc/dnsmasq.d`. Remove your own default `server=<address>` lines, or `dnsmasq` uses them next to the managed one. Also remove lists that pin names to Spaceship (`server=/<name>/127.0.0.1#5357`, e.g. a `gfwlist.conf`): foreign names go there anyway, and pinned names get no fallback. Find both:
     ```bash
     sudo grep -nE '^server=[^/]' /etc/dnsmasq.conf /etc/dnsmasq.d/*; sudo grep -lE '^server=/.*#5357' /etc/dnsmasq.conf /etc/dnsmasq.d/*
     ```
  2. Set `MANAGE_DNSMASQ=yes`, `DNSMASQ_CLIENTS_V4`, `SP_SERVER_DOMAIN`, and `UPDATE_DOMAINS=yes`. Set `DNSMASQ_CLIENTS_V6` too if DNS reaches the box over IPv6.
  3. Run `spaceship-update-lists.sh`, then restart Spaceship.
  4. Make the router fail over by itself if the box dies.

  `purge` deletes the managed file: restore your own upstream before you uninstall.

If one foreign site fails while others work, compare its DNS answer with `dig -p 5357 @127.0.0.1 <name>` on the box.

## Exclusions

- They come before every client rule, so nothing can override them.
- **A torrent client must be excluded**, or trackers see the server's address.
- A container with its own LAN address (`macvlan`, `ipvlan`) is a separate host. Excluding its Docker host does not cover it. Containers behind the host's NAT are covered.
- **Set both `EXCLUDE_V4` and `EXCLUDE_V6_HOSTS`.** The script warns if a client range has no exclusion for its family.
- The IPv6 exclusion matches the last half of the address, so the host must not use privacy addresses. On the host, `ip -6 addr show temporary` must print nothing, and `sysctl net.ipv6.conf.<interface>.use_tempaddr` must be `0` for the interface it uses. Check again after changing its network card or operating system.
- Exclude a new address **before** the host starts using it.
- Never add a test address to a host that runs a torrent client: it may start using that address. Test from a network namespace with its own `macvlan` instead.
- Connections already in the tunnel stay there after a host is excluded. Restart Spaceship to cut them.

## Test results

Live: Phicomm N1 (S905D, kernel 6.18, Ubuntu 26.04), hybrid port, real server about 100 ms away, 24 tunnel connections.

| Test | Result |
|---|---|
| New foreign connections, one client | 0 of 80 failed, mean 0.28 s |
| 20 MB download through the tunnel | about 90 Mbit/s |
| UDP 443, IPv4 and IPv6 | answered |
| `netplan apply` | rules survive, 0 of 120 requests failed |
| Reboot | TPROXY and `healthz` back after 67 s; CN sites 0 of 97 failed, foreign sites direct meanwhile |
| Spaceship stopped / crashed | direct after 1 s / at once; rules back 5 s after the crash |
| Tunnel dead, process alive | foreign sites fail for about 25 s, then go direct; back 13 s after the server returns |

In VMs with RouterOS CHR 7.25.3 also: power cut and full removal. Not tested: a busy LAN near the session limits.

## Known issues

- **One bad tunnel connection can stall new foreign connections for up to 30 s**, because Spaceship keeps giving it new sessions until it is replaced. `"mux": 24` alone does not fix this. The fix is on the Spaceship branch [`fix/avoid-suspected-connections`](https://github.com/SuzukiHonoka/spaceship/tree/fix/avoid-suspected-connections), not yet on its main branch. The results above are from a build with this fix.
- Sites blocked without the tunnel are unreachable while it is down. The fallback is a direct connection, not a second tunnel.
- Foreign services see the server's country. Remote access of media servers that detect their own public address may break; exclude such a host.
- APNIC lists where addresses are registered, not where they are used. If a CN site shows up in `/api/connections`, add its block to `EXTRA_V4`.
