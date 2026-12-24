#!/usr/bin/env bash
# Remove everything README Phase 1 installs on the transit box, then reboot:
# the reboot clears the values that only live in the kernel (NIC tuning, sysctls).
# Bypass the loop on the router first (routeros/99-emergency-bypass.rsc).
#
# Netplan is handled separately because only you know its previous content:
# restore your backup, or delete 01-transit-vlans.yaml, before rebooting.
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

systemctl disable --now pbr-transit-healthz.service pbr-transit-fw.service pbr-transit-rps.service 2>/dev/null
systemctl disable --now nf-preface.service 2>/dev/null

# networkd re-adds its policy rules while the drop-ins exist, so delete those first
for vlan in 10 20; do
    dir="/etc/systemd/network/10-netplan-eth0.${vlan}.network.d"
    rm -f "${dir}/10-transit-policy.conf"
    [ -d "$dir" ] && rmdir --ignore-fail-on-non-empty "$dir"
done
networkctl reload 2>/dev/null

if [ -x /usr/local/sbin/pbr-transit-setup.sh ]; then
    set -a
    # shellcheck source=/dev/null
    [ -f /etc/default/pbr-transit ] && . /etc/default/pbr-transit
    set +a
    /usr/local/sbin/pbr-transit-setup.sh remove
fi

rm -f /etc/systemd/system/pbr-transit-{fw,rps,healthz}.service /etc/systemd/system/nf-preface.service \
    /etc/systemd/system.conf.d/watchdog.conf \
    /etc/sysctl.d/99-pbr-transit.conf /etc/sysctl.d/98-pbr-transit-short-return.conf \
    /etc/modules-load.d/pbr-transit.conf /etc/modprobe.d/nf_preface.conf /etc/default/pbr-transit \
    /usr/local/sbin/pbr-transit-setup.sh /usr/local/sbin/pbr-transit-nic-tune.sh /usr/local/bin/pbr-transit-healthz.py
[ -d /etc/systemd/system.conf.d ] && rmdir --ignore-fail-on-non-empty /etc/systemd/system.conf.d
systemctl daemon-reload
echo "Removed. Restore your netplan file, then reboot."
