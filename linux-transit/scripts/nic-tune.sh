#!/usr/bin/env bash
set -euo pipefail

# Generic NIC, IRQ/RPS, coalescing, flow-control, and offload tuning for a
# single-port Linux L3 transit box (e.g. 4-core ARM64 SBC or mini-PC).
# Override any variable via environment or systemd drop-in.
IFACE="${TRANSIT_IFACE:-eth0}"
VLAN_LAN="${VLAN_LAN:-eth0.10}"
VLAN_WAN="${VLAN_WAN:-eth0.20}"

# Default 4-core split: pin NIC hardirq/NAPI to CPU3 (mask 8),
# steer RPS softirq forwarding to CPU0-2 (mask 7).
# NOTE: On single-NIC ARM SBCs where the NIC driver is compiled built-in (e.g.
# meson8b-dwmac), irqbalance --banmod does NOT match built-in platform drivers;
# disable irqbalance (`sudo systemctl disable --now irqbalance`) so it cannot
# override this manual IRQ pinning.
IRQ_CPU_MASK="${IRQ_CPU_MASK:-8}"
RPS_CPU_MASK="${RPS_CPU_MASK:-7}"
RPS_FLOW_CNT="${RPS_FLOW_CNT:-4096}"
RPS_SOCK_FLOW_ENTRIES="${RPS_SOCK_FLOW_ENTRIES:-32768}"
# Lock CPU governor (set empty string to leave system default untouched)
CPU_GOVERNOR="${CPU_GOVERNOR:-performance}"

# Coalescing defaults tuned for tiny-FIFO SoC GMACs (e.g. stmmac/dwmac)
RX_USECS="${RX_USECS:-25}"
TX_USECS="${TX_USECS:-1000}"
TX_FRAMES="${TX_FRAMES:-64}"

# 0. Lock CPU frequency governor (prevents ondemand ramp-up RX FIFO overflows)
if [ -n "${CPU_GOVERNOR:-}" ]; then
    for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -w "${gov}" ] && echo "${CPU_GOVERNOR}" > "${gov}" 2>/dev/null || true
    done
fi

# 1. Dynamically detect NIC IRQ (survives virtual IRQ renumbering across reboots)
NIC_IRQ=$(awk -F: -v dev="$IFACE" '$0 ~ (dev "$") {gsub(/ /, "", $1); print $1; exit}' /proc/interrupts)
if [ -n "${NIC_IRQ:-}" ] && [ -w "/proc/irq/${NIC_IRQ}/smp_affinity" ]; then
    echo "${IRQ_CPU_MASK}" > "/proc/irq/${NIC_IRQ}/smp_affinity"
fi

# 2. Configure RPS/RFS on RX queue 0
if [ -w "/sys/class/net/${IFACE}/queues/rx-0/rps_cpus" ]; then
    echo "${RPS_CPU_MASK}" > "/sys/class/net/${IFACE}/queues/rx-0/rps_cpus"
    echo "${RPS_FLOW_CNT}" > "/sys/class/net/${IFACE}/queues/rx-0/rps_flow_cnt"
    echo "${RPS_SOCK_FLOW_ENTRIES}" > /proc/sys/net/core/rps_sock_flow_entries
fi

# 3. NIC offload, coalescing & flow-control tuning (best-effort across drivers)
if command -v ethtool >/dev/null 2>&1; then
    # Enable 802.3x Pause flow control (pair with RouterOS dedicated port flow-control=auto)
    ethtool -A "${IFACE}" autoneg on rx on tx on 2>/dev/null || true

    # Drain small hardware RX FIFOs faster while batching TX completions
    ethtool -C "${IFACE}" rx-usecs "${RX_USECS}" tx-usecs "${TX_USECS}" tx-frames "${TX_FRAMES}" 2>/dev/null || true

    # Disable GRO/GSO/TSO on inline forwarding interfaces to avoid 64KB super-packet
    # software-GSO bursts on NICs without hardware TSO
    ethtool -K "${IFACE}" gro off gso off 2>/dev/null || true
    for sub in "${VLAN_LAN}" "${VLAN_WAN}"; do
        if [ -d "/sys/class/net/${sub}" ]; then
            ethtool -K "${sub}" gro off gso off tso off 2>/dev/null || true
        fi
    done
fi

# 4. Low-overhead qdisc on the inline transit NIC
if command -v tc >/dev/null 2>&1; then
    tc qdisc replace dev "${IFACE}" root pfifo_fast 2>/dev/null || true
fi
