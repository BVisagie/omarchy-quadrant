"""Real Bash readers against private sysfs, including traps for forbidden opens."""
import json
import os
from pathlib import Path
import select
import subprocess
import tempfile
import time
import unittest

from .helpers import SCRIPTS


class GpuPower(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.sys = self.root / "sys"
        self.dev = self.sys / "class/drm/card0/device"
        self.dev.mkdir(parents=True)
        (self.dev / "power").mkdir()
        (self.dev / "power/runtime_status").write_text("active\n")
        (self.dev / "power/control").write_text("auto\n")
        (self.dev / "power/autosuspend_delay_ms").write_text("5000\n")
        (self.dev / "gpu_busy_percent").write_text("0\n")
        self.control = self.root / "control"
        self.env = dict(os.environ, QUADRANT_SYS_PATH=str(self.sys),
                        QUADRANT_PROC_PATH=str(self.root / "proc"), XDG_RUNTIME_DIR=str(self.root))

    def policy(self, wanted=1, generation=2, expiry=None, target=None, vendor="amd",
               bg_not_before=None, bg_last_attempt=None):
        if expiry is None:
            expiry = time.clock_gettime_ns(time.CLOCK_BOOTTIME) // 1_000_000 + 2900
        cols = [1, generation, expiry, wanted, target or self.dev, vendor, 0, "-", "-"]
        if bg_not_before is not None:
            cols.append(bg_not_before)
            if bg_last_attempt is not None:
                cols.append(bg_last_attempt)
        temp = self.control.with_suffix(".new")
        temp.write_text("\t".join(str(c) for c in cols) + "\n")
        temp.replace(self.control)

    def stream(self, *extra, ticks=1, env=None):
        run_env = dict(env or self.env, QUADRANT_STREAM_TICKS=str(ticks))
        return subprocess.run([str(Path(SCRIPTS) / "quadrant-stream"), "250", *extra],
                              env=run_env, capture_output=True, text=True, timeout=5)

    def helper(self, controlled=False):
        args = [str(Path(SCRIPTS) / "gpu-stats"), "sample", "amd", str(self.dev)]
        if controlled:
            args += [str(self.control), "2"]
        result = subprocess.run(args, env=self.env, capture_output=True, text=True, timeout=3)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        return json.loads(result.stdout)

    def trap(self):
        # Every AMD telemetry group includes at least one of these FIFO traps.
        files = ["gpu_busy_percent", "mem_busy_percent", "mem_info_vram_used", "mem_info_vram_total",
                 "pp_dpm_sclk", "pp_dpm_mclk", "hwmon/hwmon0/temp1_input", "hwmon/hwmon0/temp2_input",
                 "hwmon/hwmon0/power1_average", "engine/gfx/busy_percent"]
        for name in files:
            path = self.dev / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.unlink(missing_ok=True)
            os.mkfifo(path)

    def test_hidden_and_sleeping_never_open_telemetry(self):
        self.trap()
        for status, wanted, expected in [("active", 0, "held"), ("suspended", 1, "sleeping"),
                                         ("suspending", 1, "transitioning"), ("resuming", 1, "transitioning"),
                                         ("error", 1, "failed"), ("bad", 1, "failed")]:
            with self.subTest(status=status, wanted=wanted):
                (self.dev / "power/runtime_status").write_text(status + "\n")
                self.policy(wanted)
                result = self.stream("--control", str(self.control), ticks=2)
                self.assertEqual(result.returncode, 0, result.stderr)
                rows = [json.loads(line) for line in result.stdout.splitlines()]
                self.assertEqual(len(rows), 2)
                self.assertTrue(all(row["gpu"]["state"] == expected and row["cpu"] for row in rows))
                self.assertEqual(self.helper(True)["state"], expected)

    def test_invalid_expired_missing_and_superseded_control_fail_closed(self):
        self.trap()
        for content in ("", "1\tgarbage\n", "$(touch /tmp/should-never-run)\n"):
            self.control.write_text(content)
            self.assertIsNone(json.loads(self.stream("--control", str(self.control)).stdout)["gpu"])
            self.assertEqual(self.helper(True)["state"], "held")
        self.policy(expiry=1)
        self.assertIsNone(json.loads(self.stream("--control", str(self.control)).stdout)["gpu"])
        self.policy(generation=3)
        self.assertEqual(self.helper(True)["state"], "held")
        self.control.unlink()
        self.assertIsNone(json.loads(self.stream("--control", str(self.control)).stdout)["gpu"])

    def test_visible_zero_and_pm_fallback_have_real_acquisition_times(self):
        self.policy()
        for status, pm in [("active", "active"), ("unsupported", "unsupported"), (None, "unavailable")]:
            path = self.dev / "power/runtime_status"
            if status is None:
                path.unlink()
            else:
                path.write_text(status + "\n")
            row = json.loads(self.stream("--control", str(self.control)).stdout)["gpu"]
            self.assertEqual((row["busy"], row["state"], row["pm"], row["generation"]), (0, "fresh", pm, 2))
            self.assertGreater(row["at"], 0)
            self.assertGreater(row["monoMs"], 0)
            self.assertIn("gpu_busy_percent=0", self.helper(True)["payload"])
        # Missing power/control with visible demand=1 stays fresh/unavailable even with negative or bogus delay.
        (self.dev / "power/runtime_status").write_text("active\n")
        (self.dev / "power/control").unlink(missing_ok=True)
        for delay in ("-1", "bogus"):
            with self.subTest(visible_missing_control_delay=delay):
                (self.dev / "power/autosuspend_delay_ms").write_text(delay + "\n")
                self.policy(wanted=1)
                row = json.loads(self.stream("--control", str(self.control)).stdout)["gpu"]
                self.assertEqual((row["state"], row["pm"], row["busy"]), ("fresh", "unavailable", 0))
                self.assertEqual((self.helper(True)["state"], self.helper(True)["pm"]), ("fresh", "unavailable"))
        (self.dev / "power/control").write_text("auto\n")
        (self.dev / "power/autosuspend_delay_ms").write_text("5000\n")

        path.write_text("active\n")
        (self.dev / "power/control").write_text("on\n")
        self.assertEqual(self.helper(True)["pm"], "disabled")

    def test_pm_read_errors_and_invalid_delays_fail_closed(self):
        self.trap()
        self.policy()
        status = self.dev / "power/runtime_status"
        status.chmod(0)
        try:
            self.assertEqual(self.helper(True)["state"], "failed")
            self.assertEqual(json.loads(self.stream("--control", str(self.control)).stdout)["gpu"]["state"], "failed")
        finally:
            status.chmod(0o600)
        (self.dev / "power/autosuspend_delay_ms").write_text("invalid\n")
        self.assertEqual(self.helper(True)["state"], "failed")
        # Direct helper callers also respect suspend, without a Store control.
        status.write_text("suspended\n")
        self.assertEqual(self.helper()["state"], "sleeping")

    def test_integrated_demand_does_not_authorize_another_physical_gpu(self):
        other = self.dev.parent.parent / "card1/device"
        other.mkdir(parents=True)
        (other / "gpu_busy_percent").write_text("64\n")
        self.trap()
        expiry = time.clock_gettime_ns(time.CLOCK_BOOTTIME) // 1_000_000 + 2900
        self.control.write_text(f"1\t2\t{expiry}\t0\t{self.dev}\tamd\t1\t{other}\tamd\n")
        self.assertEqual(self.helper(True)["state"], "held")
        row = json.loads(self.stream("--control", str(self.control)).stdout)["gpu"]
        self.assertEqual(row["state"], "held")
        result = subprocess.run([str(Path(SCRIPTS) / "gpu-stats"), "sample", "amd", str(other),
                                 str(self.control), "2"], env=self.env, capture_output=True, text=True, timeout=3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("gpu_busy_percent=64", json.loads(result.stdout)["payload"])

    def test_same_stream_toggles_and_switches_devices_without_losing_ticks(self):
        self.policy()
        proc = subprocess.Popen([str(Path(SCRIPTS) / "quadrant-stream"), "250", "--control", str(self.control)],
                                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())

        def sample():
            self.assertTrue(select.select([proc.stdout], [], [], 2)[0], "stream stalled on forbidden read")
            line = proc.stdout.readline()
            self.assertTrue(line, proc.stderr.read() if proc.poll() is not None else "empty output")
            return json.loads(line)

        self.assertEqual(sample()["gpu"]["busy"], 0)
        pid = proc.pid
        self.policy(wanted=0)
        self.trap()
        self.assertEqual(sample()["gpu"]["state"], "held")
        self.assertEqual(sample()["gpu"]["state"], "held")
        other = self.dev.parent.parent / "card1/device"
        other.mkdir(parents=True)
        (other / "gpu_busy_percent").write_text("42\n")
        self.policy(generation=3, target=other)
        row = sample()
        self.assertEqual((row["gpu"]["busy"], row["gpu"]["generation"]), (42, 3))
        self.assertEqual(proc.pid, pid)
        self.assertTrue(row["cpu"] and row["mem"] and "disk" in row and "net" in row)
        proc.terminate()
        proc.communicate(timeout=3)

    def test_observer_never_reads_telemetry_and_reports_missing_attributes(self):
        (self.dev / "vendor").write_text("0x1002\n")
        pci = self.sys / "bus/pci/devices/0000:03:00.0"
        pci.parent.mkdir(parents=True)
        pci.symlink_to(self.dev, target_is_directory=True)
        self.trap()
        result = subprocess.run([os.sys.executable, str(Path(SCRIPTS) / "amd-runtime-power.py"),
                                 "--pci", pci.name, "--duration", "0"], env=self.env,
                                capture_output=True, text=True, timeout=3)
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual([row["event"] for row in rows], ["conditions", "sample", "summary"])
        self.assertTrue(any("error" in entry for entry in rows[0]["reads"]))
        self.assertIsNone(rows[-1]["delta_ms"]["runtime_suspended_time"])
        self.assertFalse(any("gpu_busy_percent" in entry["path"] for row in rows for entry in row.get("reads", [])))

    def test_background_demand_pm_matrix_fifo_traps_and_helper_rejection(self):
        # Trap every non-history telemetry file so demand=2 proves it only opens busy + VRAM.
        non_history = ["mem_busy_percent", "pp_dpm_sclk", "pp_dpm_mclk",
                       "hwmon/hwmon0/temp1_input", "hwmon/hwmon0/temp2_input",
                       "hwmon/hwmon0/power1_average", "engine/gfx/busy_percent"]
        for name in non_history:
            path = self.dev / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.unlink(missing_ok=True)
            os.mkfifo(path)
        (self.dev / "gpu_busy_percent").write_text("18\n")
        (self.dev / "mem_info_vram_used").write_text("200\n")
        (self.dev / "mem_info_vram_total").write_text("1000\n")

        uptime = self.root / "uptime"
        uptime.write_text("100.00 0.00\n")
        env = dict(self.env, QUADRANT_UPTIME_PATH=str(uptime))

        # Active + auto + 5000ms -> eligible at 10000ms; second tick cools down; helper stays held!
        self.policy(wanted=2, expiry=106000, bg_not_before=0, bg_last_attempt=0)
        self.assertEqual(
            json.loads(subprocess.run(
                [str(Path(SCRIPTS) / "gpu-stats"), "sample", "amd", str(self.dev), str(self.control), "2"],
                env=env, capture_output=True, text=True, timeout=3).stdout)["state"],
            "held",
        )
        rows = [json.loads(line)["gpu"] for line in self.stream("--control", str(self.control), ticks=2, env=env).stdout.splitlines()]
        self.assertEqual(rows[0]["state"], "background")
        self.assertEqual((rows[0]["busy"], rows[0]["vrU"], rows[0]["vrT"], rows[0]["intervalMs"], rows[0]["nextBgMs"]),
                         (18, 200, 1000, 10000, 110000))
        self.assertEqual(rows[1]["state"], "cooldown")
        self.assertEqual(rows[1]["nextBgMs"], 110000)

        # demand=2 rejected for non-AMD vendor.
        self.policy(wanted=2, expiry=106000, vendor="intel", bg_not_before=0, bg_last_attempt=0)
        self.assertIsNone(json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"])

        # Partial VRAM-only background read succeeds; all-unreadable emits state="failed".
        (self.dev / "gpu_busy_percent").unlink()
        self.policy(wanted=2, expiry=106000, bg_not_before=0, bg_last_attempt=0)
        row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
        self.assertEqual((row["state"], row["busy"], row["vrU"], row["vrT"]), ("background", None, 200, 1000))
        (self.dev / "mem_info_vram_used").unlink()
        row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
        self.assertEqual(row["state"], "failed")

    def test_background_pm_eligibility_matrix_and_zero_clock(self):
        self.trap()
        uptime = self.root / "uptime"
        uptime.write_text("100.00 0.00\n")
        env = dict(self.env, QUADRANT_UPTIME_PATH=str(uptime))
        self.policy(wanted=2, expiry=106000, bg_not_before=0, bg_last_attempt=0)

        # Sleeping / transitioning / unsupported / missing status / missing control / >58s delay never open telemetry.
        cases = [
            ("suspended", "auto", "5000", "sleeping", None),
            ("suspending", "auto", "5000", "transitioning", None),
            ("resuming", "auto", "5000", "transitioning", None),
            ("unsupported", "auto", "5000", "held", "pm"),
            (None, "auto", "5000", "held", "pm"),
            ("active", None, "5000", "held", "pm"),
            ("active", "auto", "58001", "held", "pm"),
            ("active", "auto", "2147483648", "failed", None),
            ("active", "auto", "bogus", "failed", None),
        ]
        for status, control, delay, expected_state, expected_reason in cases:
            with self.subTest(status=status, control=control, delay=delay):
                for fname, val in [("runtime_status", status), ("control", control), ("autosuspend_delay_ms", delay)]:
                    p = self.dev / "power" / fname
                    if val is None:
                        p.unlink(missing_ok=True)
                    else:
                        p.write_text(val + "\n")
                row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
                self.assertEqual(row["state"], expected_state)
                if expected_reason is not None:
                    self.assertEqual(row["bgReason"], expected_reason)

        # Invalid/zero boot clock fails closed without opening telemetry.
        (self.dev / "power/runtime_status").write_text("active\n")
        (self.dev / "power/control").write_text("auto\n")
        (self.dev / "power/autosuspend_delay_ms").write_text("5000\n")
        for bad_clock in ("0.00 0.00\n", "bad\n", "100.0 0.00\n", "100..00 0.00\n", "00.50 0.00\n"):
            with self.subTest(bad_clock=bad_clock):
                uptime.write_text(bad_clock)
                parsed = json.loads(self.stream("--control", str(self.control), env=env).stdout)
                self.assertIsNone(parsed["gpu"])
                self.assertEqual(parsed["up"], 0)
                self.assertTrue(parsed["cpu"])

        # Missing power/control must not parse autosuspend_delay_ms (stays unavailable / held for demand=2).
        uptime.write_text("100.00 0.00\n")
        (self.dev / "power/runtime_status").write_text("active\n")
        (self.dev / "power/control").unlink(missing_ok=True)
        for delay in ("-1", "bogus"):
            with self.subTest(missing_control_delay=delay):
                (self.dev / "power/autosuspend_delay_ms").write_text(delay + "\n")
                self.policy(wanted=2, expiry=106000, bg_not_before=0, bg_last_attempt=0)
                row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
                self.assertEqual((row["state"], row["pm"], row["bgReason"]), ("held", "unavailable", "pm"))

    def test_malformed_control_columns_cannot_bypass_cooldown(self):
        self.trap()
        uptime = self.root / "uptime"
        uptime.write_text("100.00 0.00\n")
        env = dict(self.env, QUADRANT_UPTIME_PATH=str(uptime))
        base = f"1\t2\t106000\t2\t{self.dev}\tamd\t0\t-\t-"
        # Empty col 10 shifting col 11, trailing tabs, extra cols, leading tab, extra lines all fail closed.
        malformed = [
            f"{base}\t\t99000\n",
            f"{base}\t0\t99000\t\n",
            f"{base}\t\n",
            f"\t{base}\n",
            f"{base}\t0\t99000\t123\n",
            f"{base}\t0\t99000\n\n",
            f"{base}\t0\t99000\nextra\n",
        ]
        for raw in malformed:
            with self.subTest(raw=raw):
                self.control.write_text(raw)
                self.assertIsNone(json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"])

        # Properly serialized 0,99000 at clock 100000 enforces cooldown until 109000 (zero telemetry opens).
        self.policy(wanted=2, expiry=106000, bg_not_before=0, bg_last_attempt=99000)
        row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
        self.assertEqual((row["state"], row["nextBgMs"]), ("cooldown", 109000))

    def test_background_deadline_equality_restart_and_pm_delay_changes(self):
        (self.dev / "gpu_busy_percent").write_text("25\n")
        uptime = self.root / "uptime"
        env = dict(self.env, QUADRANT_UPTIME_PATH=str(uptime))

        # Exact equality: now == not_before acquires; now < not_before cools down.
        uptime.write_text("109.99 0.00\n")
        self.policy(wanted=2, expiry=115000, bg_not_before=110000, bg_last_attempt=100000)
        row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
        self.assertEqual(row["state"], "cooldown")
        uptime.write_text("110.00 0.00\n")
        row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
        self.assertEqual((row["state"], row["busy"], row["nextBgMs"]), ("background", 25, 120000))

        # After restart with bg_last_attempt=100000 and bg_not_before=110000, PM delay increases to 20000ms
        # (requiring 22000ms quiet -> deadline extends to 122000ms!).
        (self.dev / "power/autosuspend_delay_ms").write_text("20000\n")
        uptime.write_text("115.00 0.00\n")
        self.policy(wanted=2, expiry=121000, bg_not_before=110000, bg_last_attempt=100000)
        proc = subprocess.Popen([str(Path(SCRIPTS) / "quadrant-stream"), "250", "--control", str(self.control)],
                                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        row1 = json.loads(proc.stdout.readline())["gpu"]
        self.assertEqual((row1["state"], row1["nextBgMs"], row1["intervalMs"]), ("cooldown", 122000, 22000))
        # Now decrease PM delay back to 5000ms BEFORE Store echoes 122000ms: local committed deadline MUST NOT shorten!
        (self.dev / "power/autosuspend_delay_ms").write_text("5000\n")
        uptime.write_text("116.00 0.00\n")
        self.policy(wanted=2, expiry=122000, bg_not_before=110000, bg_last_attempt=100000)
        row2 = json.loads(proc.stdout.readline())["gpu"]
        self.assertEqual((row2["state"], row2["nextBgMs"]), ("cooldown", 122000))
        proc.terminate()
        proc.communicate(timeout=3)

        # control=on, negative delay, and missing delay all use 10000ms background cadence.
        for control, delay, expected_pm in [("on", "5000", "disabled"), ("auto", "-1", "disabled"), ("auto", None, "active")]:
            with self.subTest(control=control, delay=delay):
                (self.dev / "power/control").write_text(control + "\n")
                dp = self.dev / "power/autosuspend_delay_ms"
                if delay is None:
                    dp.unlink(missing_ok=True)
                else:
                    dp.write_text(delay + "\n")
                uptime.write_text("200.00 0.00\n")
                self.policy(wanted=2, expiry=206000, bg_not_before=0, bg_last_attempt=0)
                row = json.loads(self.stream("--control", str(self.control), env=env).stdout)["gpu"]
                self.assertEqual((row["state"], row["pm"], row["intervalMs"], row["nextBgMs"]),
                                 ("background", expected_pm, 10000, 210000))
