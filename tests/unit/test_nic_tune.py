"""Tests for linux-transit/scripts/nic-tune.sh against a fake /sys and /proc."""

import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "linux-transit/scripts/nic-tune.sh"
OLD_BASH = subprocess.run(
    ["bash", "-c", "((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 403))"], check=False
).returncode == 0


@unittest.skipIf(OLD_BASH, "needs bash 4.3+")
class NicTune(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)

    def write(self, path, text=""):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        return target

    def tune(self, cpus="0-3", queues=1, irqs=(("22", "eth0"),), driver="meson8b-dwmac", broken=(), pause="",
             args=(), system_state="running", **env):
        self.write("sys/devices/system/cpu/online", cpus + "\n")
        for queue in range(queues):
            self.write(f"sys/class/net/eth0/queues/rx-{queue}/rps_cpus", "unset")
            self.write(f"sys/class/net/eth0/queues/rx-{queue}/rps_flow_cnt", "unset")
        (self.root / "drivers" / driver).mkdir(parents=True)
        (self.root / "sys/class/net/eth0/device").mkdir(exist_ok=True)
        (self.root / "sys/class/net/eth0/device/driver").symlink_to(self.root / "drivers" / driver)
        self.write("proc/interrupts", "  CPU0\n" + "".join(f" {n}:  0  0  GIC  40 Level  {name}\n" for n, name in irqs))
        for number, _ in irqs:
            if number in broken:
                (self.root / f"proc/irq/{number}/smp_affinity").mkdir(parents=True)  # writes fail
            else:
                self.write(f"proc/irq/{number}/smp_affinity", "unset")
        self.write("pause", pause)
        for tool in ("ethtool", "tc", "sleep"):
            self.write(f"bin/{tool}", f'#!/bin/sh\necho "{tool} $*" >> "{self.root}/calls"\n'
                                      f'[ "$1" != -a ] || cat "{self.root}/pause"\n').chmod(0o755)
        self.write("bin/systemctl", f'#!/bin/sh\necho "{system_state}"\n').chmod(0o755)
        self.write("calls")
        result = subprocess.run(
            ["bash", str(SCRIPT), *args], check=False, capture_output=True, text=True,
            env={"PATH": f"{self.root}/bin:{os.environ['PATH']}", "SYS_ROOT": f"{self.root}/sys",
                 "PROC_ROOT": f"{self.root}/proc", **env})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.log = result.stderr
        self.calls = (self.root / "calls").read_text()
        return result

    def affinity(self, irq):
        return (self.root / f"proc/irq/{irq}/smp_affinity").read_text().strip()

    def rps(self, queue=0):
        return (self.root / f"sys/class/net/eth0/queues/rx-{queue}/rps_cpus").read_text().strip()

    def test_four_core_single_queue_matches_the_measured_split(self):
        self.tune()
        self.assertEqual((self.affinity(22), self.rps()), ("8", "7"))

    def test_masks_follow_online_cpus(self):
        for cpus, irq_mask, rps_mask in (("0-1", "2", "1"), ("0", "1", "0"), ("0,2", "4", "1"),
                                         ("0-39", "80,00000000", "7f,ffffffff")):
            with self.subTest(cpus=cpus):
                self.setUp()
                self.tune(cpus=cpus)
                self.assertEqual((self.affinity(22), self.rps()), (irq_mask, rps_mask))

    def test_failed_affinity_write_is_logged_and_the_rest_still_applies(self):
        self.tune(broken=("22",))
        self.assertIn("FAILED: write '8' to", self.log)
        self.assertIn("1 setting(s) failed", self.log)
        self.assertEqual(self.rps(), "7")
        self.assertIn("ethtool -C eth0", self.calls)
        self.assertIn("ethtool -K eth0 gro off", self.calls)

    def test_multi_queue_names(self):
        irqs = (("30", "eth0"), ("31", "eth0-TxRx-0"), ("32", "eth0-TxRx-1"), ("33", "veth0"), ("34", "eth0-TxRx-10"))
        self.tune(cpus="0-3", queues=2, irqs=irqs, driver="igb")
        self.assertEqual([self.affinity(i) for i in (31, 32, 34)], ["1", "2", "4"])
        self.assertEqual([self.affinity(i) for i in (30, 33)], ["unset", "unset"])
        self.assertEqual([self.rps(0), self.rps(1)], ["8", "8"])

    def test_queue_number_is_not_read_from_the_pci_address(self):
        irqs = (("31", "mlx5_comp0@pci:0000:03:00.0"), ("32", "mlx5_comp1@pci:0000:03:00.0"))
        for number, _ in irqs:
            self.write(f"sys/class/net/eth0/device/msi_irqs/{number}")
        self.tune(cpus="0-3", queues=2, irqs=irqs, driver="mlx5_core")
        self.assertEqual([self.affinity(i) for i in (31, 32)], ["1", "2"])

    def test_queue_per_cpu_turns_rps_off(self):
        self.tune(cpus="0-1", queues=2, irqs=(("31", "eth0-rx-0"), ("32", "eth0-rx-1")), driver="igb")
        self.assertEqual([self.rps(0), self.rps(1)], ["0", "0"])

    def test_small_fifo_settings_only_on_stmmac_or_opt_in(self):
        self.tune(driver="igb")
        self.assertEqual(self.calls, "")
        self.setUp()
        self.tune(driver="igb", SMALL_FIFO_TUNE="yes")
        self.assertIn("tc qdisc replace dev eth0 root pfifo_fast", self.calls)

    def test_pause_frames_only_with_own_router_port(self):
        for mode, expected in (("shared", False), ("hybrid", True), ("dedicated", True)):
            with self.subTest(mode=mode):
                self.setUp()
                self.tune(TRANSIT_PORT_MODE=mode)
                self.assertEqual("ethtool -A" in self.calls, expected)

    def test_link_is_not_restarted_when_pause_frames_are_on(self):
        report = "Pause parameters for eth0:\nAutonegotiate:\ton\nRX:\t\ton\nTX:\t\t{}\nRX negotiated: on\nTX negotiated: on\n"
        for tx, restarts in (("on", False), ("off", True)):
            with self.subTest(tx=tx):
                self.setUp()
                self.tune(TRANSIT_PORT_MODE="hybrid", pause=report.format(tx))
                self.assertEqual("ethtool -A" in self.calls, restarts)

    def test_rfs_is_left_alone(self):
        self.tune()
        self.assertEqual((self.root / "sys/class/net/eth0/queues/rx-0/rps_flow_cnt").read_text(), "unset")

    def test_explicit_masks_win(self):
        self.tune(IRQ_CPU_MASK="2", RPS_CPU_MASK="d")
        self.assertEqual((self.affinity(22), self.rps()), ("2", "d"))

    def test_stop_disables_pause_frames_and_drains_only_on_shutdown(self):
        for mode, state, expect_pause_off, expect_drain in (
            ("hybrid", "stopping", True, True),
            ("dedicated", "stopping", True, True),
            ("dedicated", "running", False, False),
            ("shared", "stopping", False, True),
            ("shared", "running", False, False),
        ):
            with self.subTest(mode=mode, state=state):
                self.setUp()
                self.tune(args=("stop",), system_state=state, TRANSIT_PORT_MODE=mode)
                self.assertEqual("ethtool -A eth0 autoneg off rx off tx off" in self.calls, expect_pause_off)
                self.assertEqual("sleep 15" in self.calls, expect_drain)


if __name__ == "__main__":
    unittest.main()
