#!/usr/bin/env bash
# NIC, IRQ/RPS and offload tuning for a single-port Linux L3 transit box.
#   nic-tune.sh [start]   apply tuning (default)
#   nic-tune.sh stop      drain on system shutdown and turn off pause frames
# A setting that cannot be applied is logged and skipped, never fatal.
# Override any variable in /etc/default/pbr-transit.
set -uo pipefail

ACTION="${1:-start}"
case "$ACTION" in
    start | stop) ;;
    *) echo "usage: $0 [start|stop]" >&2; exit 2 ;;
esac

IFACE="${TRANSIT_IFACE:-eth0}"
VLAN_LAN="${VLAN_LAN:-eth0.10}"
VLAN_WAN="${VLAN_WAN:-eth0.20}"

# How the box is cabled: shared (LAN bridge/switch), hybrid or dedicated (own router port).
# Pause frames are only enabled for hybrid and dedicated: on a shared switch they
# can stall unrelated ports.
TRANSIT_PORT_MODE="${TRANSIT_PORT_MODE:-shared}"

# Seconds to keep forwarding after healthz stops during a graceful reboot/shutdown so
# RouterOS transit-monitor fails open cleanly before the NIC halts (0 = skip).
SHUTDOWN_DRAIN_SECONDS="${SHUTDOWN_DRAIN_SECONDS:-15}"

# GRO/GSO off, pfifo_fast and the coalescing values below help NICs with a tiny RX
# FIFO and no hardware TSO (stmmac/dwmac) and hurt most others.
# auto = only on those drivers, yes = always, no = never.
SMALL_FIFO_TUNE="${SMALL_FIFO_TUNE:-auto}"
RX_USECS="${RX_USECS:-25}"
TX_USECS="${TX_USECS:-1000}"
TX_FRAMES="${TX_FRAMES:-64}"

# Hex CPU masks. Empty = derive from the online CPUs and the NIC's queue count.
IRQ_CPU_MASK="${IRQ_CPU_MASK:-}"
RPS_CPU_MASK="${RPS_CPU_MASK:-}"

# Empty = leave the CPU governor alone.
CPU_GOVERNOR="${CPU_GOVERNOR-performance}"

# Overridable so tests can use a fake tree.
SYS="${SYS_ROOT:-/sys}"
PROC="${PROC_ROOT:-/proc}"

failed=0
log() { echo "nic-tune: $*" >&2; }
fail() { log "FAILED: $*"; failed=$((failed + 1)); }

set_file() { # value path
    if { echo "$1" > "$2"; } 2>/dev/null; then
        log "$2 = $1"
    else
        fail "write '$1' to $2"
    fi
}

run() {
    local out
    if out=$("$@" 2>&1); then
        log "ok: $*"
    else
        fail "$*: ${out//$'\n'/ }"
    fi
}

online_cpus() { # "0-2,5" -> 0 1 2 5
    local part
    local -a parts
    IFS=, read -ra parts < "${SYS}/devices/system/cpu/online"
    for part in "${parts[@]}"; do
        seq "${part%-*}" "${part#*-}"
    done
}

cpu_mask() { # cpu... -> kernel bitmap: comma-separated 32-bit words
    local -a words=(0)
    local cpu i out
    for cpu in "$@"; do
        while [ "${#words[@]}" -le $((cpu / 32)) ]; do words+=(0); done
        words[cpu / 32]=$((words[cpu / 32] | 1 << (cpu % 32)))
    done
    printf -v out '%x' "${words[-1]}"
    for ((i = ${#words[@]} - 2; i >= 0; i--)); do
        printf -v out '%s,%08x' "$out" "${words[i]}"
    done
    echo "$out"
}

# Prints "irq name", one per line. Queue vectors are named after the interface
# (eth0, eth0-TxRx-0, eth0-rx-0); drivers that use other names (virtio, mlx5)
# are found through the device's MSI list.
nic_irqs() {
    local by_name dir irq
    by_name=$(awk -v dev="$IFACE" '
        { irq = $1; sub(/:$/, "", irq); name = $NF }
        irq ~ /^[0-9]+$/ && name == dev { bare = bare irq " " name "\n" }
        irq ~ /^[0-9]+$/ && index(name, dev "-") == 1 { queue = queue irq " " name "\n" }
        END { printf "%s", (queue != "" ? queue : bare) }' "${PROC}/interrupts")
    if [ -n "$by_name" ]; then
        echo "$by_name"
        return
    fi
    for dir in "${SYS}/class/net/${IFACE}/device/msi_irqs" "${SYS}/class/net/${IFACE}/device/../msi_irqs"; do
        [ -d "$dir" ] || continue
        for irq in "$dir"/*; do
            awk -v irq="${irq##*/}" '$1 == irq ":" { print irq, $NF }' "${PROC}/interrupts"
        done
        return
    done
}

if [ ! -d "${SYS}/class/net/${IFACE}" ]; then
    log "interface ${IFACE} not found, nothing to do"
    exit 1
fi

if [ "$ACTION" = stop ]; then
    # Only act during system shutdown/reboot; a manual "systemctl restart pbr-transit-rps"
    # must not drain or double-bounce the link.
    if [ "$(systemctl is-system-running 2>/dev/null || true)" != stopping ]; then
        log "stop skipped (system is not shutting down)"
        exit 0
    fi
    if [ "${SHUTDOWN_DRAIN_SECONDS:-0}" -gt 0 ] 2>/dev/null; then
        log "draining ${SHUTDOWN_DRAIN_SECONDS}s for router fail-open before halt"
        sleep "$SHUTDOWN_DRAIN_SECONDS"
    fi
    # Turn off 802.3x pause frames before the kernel stops draining RX DMA, so a halting
    # small-FIFO NIC cannot blast XOFF frames and trigger a switch-chip reset on the router.
    case "$TRANSIT_PORT_MODE" in
        hybrid | dedicated) run ethtool -A "$IFACE" autoneg off rx off tx off ;;
        shared) ;;
        *) fail "unknown TRANSIT_PORT_MODE '${TRANSIT_PORT_MODE}' (use shared, hybrid or dedicated)" ;;
    esac
    log "stop done, ${failed} setting(s) failed"
    exit 0
fi

mapfile -t cpus < <(online_cpus)
rx_queues=("${SYS}/class/net/${IFACE}/queues/rx-"*)
mapfile -t irqs < <(nic_irqs | sort -n)
driver=$(basename "$(readlink -f "${SYS}/class/net/${IFACE}/device/driver" 2>/dev/null)" 2>/dev/null)
log "${IFACE}: driver=${driver:-unknown} online_cpus=${#cpus[@]} rx_queues=${#rx_queues[@]} irqs=${#irqs[@]} port_mode=${TRANSIT_PORT_MODE}"

# 1. CPU governor (frequency ramp-up causes RX FIFO overflows)
if [ -n "$CPU_GOVERNOR" ]; then
    for gov in "${SYS}"/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -e "$gov" ] && set_file "$CPU_GOVERNOR" "$gov"
    done
fi

# 2. IRQ affinity. One queue: last online CPU. Several: one CPU per queue, in order.
declare -A irq_cpus=()
[ "${#irqs[@]}" -gt 0 ] || log "no IRQ found for ${IFACE}, affinity unchanged"
position=0
for entry in "${irqs[@]}"; do
    irq="${entry%% *}"
    name="${entry#* }"
    name="${name%%@*}"   # mlx5_comp3@pci:0000:03:00.0: the end is a PCI address
    queue=$(grep -oE '[0-9]+$' <<< "$name") || queue=$position
    position=$((position + 1))
    if [ -n "$IRQ_CPU_MASK" ]; then
        set_file "$IRQ_CPU_MASK" "${PROC}/irq/${irq}/smp_affinity"
        continue
    fi
    if [ "${#rx_queues[@]}" -eq 1 ]; then
        cpu="${cpus[-1]}"
    else
        cpu="${cpus[$((10#$queue % ${#cpus[@]}))]}"
    fi
    irq_cpus[$cpu]=1
    set_file "$(cpu_mask "$cpu")" "${PROC}/irq/${irq}/smp_affinity"
done

# 3. RPS on every RX queue: spread softirq work over the CPUs that take no NIC IRQ.
#    With no such CPU (single core, or a queue per CPU) RPS only adds overhead: 0 = off.
#    RFS is not used: it follows local sockets, which forwarded packets never reach.
if [ -n "$RPS_CPU_MASK" ]; then
    rps_mask="$RPS_CPU_MASK"
else
    [ "${#irq_cpus[@]}" -gt 0 ] || irq_cpus[${cpus[-1]}]=1
    rps_cpus=()
    for cpu in "${cpus[@]}"; do
        [ -n "${irq_cpus[$cpu]:-}" ] || rps_cpus+=("$cpu")
    done
    rps_mask=$(cpu_mask "${rps_cpus[@]}")
fi
for rx_queue in "${rx_queues[@]}"; do
    [ -e "${rx_queue}/rps_cpus" ] && set_file "$rps_mask" "${rx_queue}/rps_cpus"
done

# 4. 802.3x pause frames (pair with tx/rx-flow-control=auto on the router port).
#    Setting them restarts the link for seconds, which at boot breaks whatever starts
#    at the same time (e.g. NFS mounts), so do it only when they are not on yet.
pause_frames_on() {
    [ "$(ethtool -a "$IFACE" 2>/dev/null | grep -cE '^(Autonegotiate|RX|TX):[[:space:]]+on$')" = 3 ]
}
case "$TRANSIT_PORT_MODE" in
    hybrid | dedicated)
        if pause_frames_on; then
            log "pause frames already on"
        else
            run ethtool -A "$IFACE" autoneg on rx on tx on
        fi
        ;;
    shared) log "port mode is shared: pause frames unchanged" ;;
    *) fail "unknown TRANSIT_PORT_MODE '${TRANSIT_PORT_MODE}' (use shared, hybrid or dedicated)" ;;
esac

# 5. Small-FIFO NICs only
if [ "$SMALL_FIFO_TUNE" = auto ]; then
    case "$driver" in
        *dwmac* | *stmmac*) SMALL_FIFO_TUNE=yes ;;
        *) SMALL_FIFO_TUNE=no ;;
    esac
fi
if [ "$SMALL_FIFO_TUNE" = yes ]; then
    run ethtool -C "$IFACE" rx-usecs "$RX_USECS" tx-usecs "$TX_USECS" tx-frames "$TX_FRAMES"
    run ethtool -K "$IFACE" gro off gso off
    for vlan in "$VLAN_LAN" "$VLAN_WAN"; do
        [ -d "${SYS}/class/net/${vlan}" ] && run ethtool -K "$vlan" gro off gso off tso off
    done
    run tc qdisc replace dev "$IFACE" root pfifo_fast
else
    log "driver ${driver:-unknown}: offloads, coalescing and qdisc unchanged (SMALL_FIFO_TUNE=yes to force)"
fi

log "done, ${failed} setting(s) failed"
exit 0
