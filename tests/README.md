# Tests

| Suite | Runs in CI | Command |
|---|---|---|
| Unit: health endpoint, NIC tuning against a fake `/sys`, Spaceship TPROXY rules with stubbed tools | yes | `python3 -m unittest discover -s tests/unit` |
| Integration: loop, NAT, fault injection, idempotency and removal in network namespaces | yes | `sudo tests/integration/run.sh` |
| RouterOS: the real `.rsc` files on a CHR virtual router | no, needs KVM and a CHR image | `sudo tests/chr/run.sh chr-<version>.img.zip` |

In the integration test a Linux namespace stands in for RouterOS. The CHR suite is what proves the RouterOS scripts. Each scenario gets its own container and router, and all run in parallel in about 1.5 minutes. Use the version your router runs. An unlicensed CHR is limited to 1 Mbps per interface: fine for correctness, useless for throughput.

## CHR results, RouterOS 7.25.3

| Scenario | Result |
|---|---|
| `drop` | IPv4 or IPv6 `DROP` in `FORWARD`: direct routing after 9-12 s. One lost probe changes nothing |
| `path` | Missing IPv6 default route or blocked VLAN 20: direct routing after 9-10 s |
| `outage` | 18 s ISP outage, or 100 pings/s from the WAN against a raw ICMP rate limit: loop stays on. Dead box: direct routing after 9-10 s |
| `survive` | Open downloads pause 13 s when the box dies, then finish; recovery does not interrupt them |
| `udp` | `04` imported with the box down leaves UDP direct; imported with it up starts the loop. All files import without any raw firewall rules |
| `bypass` | `03` and `99` finish under connection churn, also in the middle of the monitor enabling the loop. A monitor re-enabled with a dead box leaves the loop off |
| `bulk` | A 45 kB/s IPv6 download continues while the loop goes off and on twice, no `INVALID` packets. With the old switching order it got stuck for good |
| `short-return` | A 200 KB download sends 48 KB of return traffic through the box instead of 204 KB. `INVALID` packets: 22-27 without `nf_conntrack_tcp_be_liberal`, 0 with it |

## RouterOS behaviour the scripts rely on

Observed on 7.25.3; worth rechecking after a major upgrade:

- Global variables survive between scheduler runs only if the script and scheduler have the `policy` permission. Netwatch scripts never share or keep them.
- `raw` and `mangle` changes take effect up to 1 second apart. Enabling both at once broke every connection opened in that second. For IPv6 the order is reversed (mangle first): `notrack` alone hides the client's ACKs from conntrack, and a fast download is then dropped as invalid for good.
- `place-before=[find ...]` with no match aborts the whole import.
- `connection/remove` raises `no such item` if an entry expires first. The scripts no longer remove connections at all: doing so discarded the NAT mapping and cut every open download.
- Netwatch waits 5 minutes before its first probe unless `startup-delay` is set.

## nf_preface

Tested in an Ubuntu 26.04 VM (kernel 7.0) with v0.3.0, passive and `ACTIVE_TX=1` builds: 50 connections per run (downloads, uploads, long-lived, slow-start, server-speaks-first), IPv4 and IPv6, with and without the 64 KB limit. The active build handled every connection exactly once in all runs. Reproduce the setup with `BOX_PID=1 KEEP=1 tests/integration/run.sh` in a throwaway VM, which uses the VM's own namespace as the transit box.
