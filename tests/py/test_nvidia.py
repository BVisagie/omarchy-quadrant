"""NVIDIA coverage uses only private PCI trees and counting vendor stubs."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from .helpers import load_script, nvidia_fixture

helper = load_script("gpu-nvidia.py")
SLOT = "0000:03:00.0"
OTHER = "0000:08:00.0"


class Nvidia(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.calls = self.root / "calls"
        self.calls.touch()
        self.stub = self.root / "nvidia-smi"
        self.stub.write_text("""#!/usr/bin/env python3
import os, pathlib, sys, time
root = pathlib.Path(os.environ["QUADRANT_SYS_PATH"])
with (root / "calls").open("a") as out:
    print(*sys.argv[1:], file=out)
if os.getenv("SUSPEND"):
    (root / "bus/pci/devices" / os.environ["SUSPEND"] / "power/runtime_status").write_text("suspended")
if "--query-gpu=" in sys.argv[3]:
    if os.getenv("FAIL"): sys.exit(7)
    if os.getenv("HANG"): time.sleep(10)
    if os.getenv("HUGE"): print("x" * 80000)
    print("0, Test GPU, 0, 3, 5, 65, 0, 18, 19")
else:
    for pid in range(10000000, 10000045): print(f"{pid}, 3")
""")
        self.stub.chmod(0o755)
        self.script = nvidia_fixture(self.root, self.stub)
        self.devices = self.root / "bus/pci/devices"
        self.power = self.devices / SLOT / "power"

    def card(self, slot=SLOT, delay="10000", status="active", control="auto", kind="0x030200"):
        dev = self.devices / slot
        power = dev / "power"
        power.mkdir(exist_ok=True, parents=True)
        (dev / "vendor").write_text("0x10de\n")
        (dev / "class").write_text(kind + "\n")
        for key, value in [("runtime_status", status), ("control", control), ("autosuspend_delay_ms", delay)]:
            if value is not None:
                (power / key).write_text(value + "\n")
            else:
                (power / key).unlink(missing_ok=True)
        return power

    def request(self, target=SLOT, mode="summary", deadline=0, valid=True, **extra):
        result = subprocess.run([self.script, "sample", "nvidia", target, mode, str(deadline)],
                                env=dict(os.environ, QUADRANT_SYS_PATH=str(self.root), **extra),
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode == 0, valid, result.stderr + result.stdout)
        data = json.loads(result.stdout)
        self.assertEqual(data["ok"], valid)
        return data

    def test_quiet_delays_and_cap(self):
        for delay, expected in [("-1", 0), ("-2147483648", 0), ("0", 1000), ("5000", 6000), ("10000", 11000),
                                (None, 6000), ("12x", 6000), ("2147483648", 6000), ("9" * 100, 6000),
                                ("59000", 60000), ("2147483647", 60000)]:
            with self.subTest(delay=delay):
                self.card(delay=delay)
                self.assertEqual(helper.policy(self.root, SLOT), ("eligible", "active", expected))
        self.card(control="on")
        self.assertEqual(helper.policy(self.root, SLOT), ("eligible", "disabled", 0))
        self.card(delay=None)
        (self.power / "autosuspend_delay_ms").mkdir()
        self.assertEqual(self.request()["quietMs"], 6000)

    def test_visible_fallback_and_legacy_index(self):
        for status in (None, "unsupported"):
            self.card(status=status)
            data = self.request(target="0")
            self.assertEqual((data["state"], data["pm"], data["quietMs"]), ("fresh", "unavailable", 0))
        self.card(OTHER)
        self.assertEqual(self.request(target="0")["state"], "unresolved")
        self.assertEqual(self.request(target="0000:01:00.0")["state"], "unresolved")
        for target, mode, deadline in [("", "detail", 0), ("1", "summary", 0), (SLOT, "unknown", 0),
                                       (SLOT, "summary", "100x"), ("-h", "summary", 0)]:
            self.request(target, mode, deadline, valid=False)
        self.assertEqual(len(self.calls.read_text().splitlines()), 2)

    def test_no_query_for_suppression_or_incomplete_scans(self):
        vmd = self.devices / "10000:e0:1d.0"
        vmd.mkdir(parents=True)
        (vmd / "vendor").write_text("0x8086\n")
        (vmd / "class").write_text("0x010802\n")
        self.card(OTHER, status="suspended", kind="0x040300")  # HDMI audio
        for status, state in [("suspended", "sleeping"), ("resuming", "transitioning"),
                              ("suspending", "transitioning"), ("nonsense", "invalid")]:
            self.card(status=status)
            self.assertEqual(self.request()["state"], state)
        self.card(control="unknown")
        self.assertEqual(self.request()["state"], "invalid")
        self.card()
        self.assertEqual(helper.policy(self.root, SLOT)[0], "eligible")
        peer = self.card("10000:e1:00.0", status="suspended")
        self.assertEqual(self.request()["state"], "blocked")
        shutil.rmtree(peer.parent)
        bad = self.devices / "100000000:00:00.0"
        bad.mkdir()
        self.assertEqual(self.request()["state"], "incomplete")
        bad.rmdir()
        peer = self.card(OTHER, status="suspended")
        self.assertEqual(self.request()["state"], "blocked")
        (peer / "runtime_status").unlink()
        (peer / "runtime_status").mkdir()
        self.assertEqual(self.request()["state"], "blocked")
        (peer.parent / "class").unlink()
        self.assertEqual(self.request()["state"], "incomplete")
        self.assertEqual(self.calls.read_text(), "")

    def test_query_count_cooldown_and_mid_pass_state_change(self):
        self.card(delay="0")
        self.card(OTHER)
        first = self.request()
        self.assertEqual(first["nextMs"], first["monoMs"] + 11000)
        self.assertNotIn("apps", first)
        meta = self.request(mode="detail", deadline=first["nextMs"])
        self.assertEqual((meta["state"], meta["nextMs"]), ("cooldown", 0))
        self.assertEqual(len(self.calls.read_text().splitlines()), 1)
        full = self.request(mode="detail")
        self.assertEqual(len(full["apps"].splitlines()), 32)
        self.assertGreaterEqual(full["nextMs"], full["acquiredMs"] + 11000)
        blocked = self.request(mode="detail", SUSPEND=OTHER)
        self.assertEqual(blocked["state"], "blocked")
        self.assertEqual(blocked["nextMs"], blocked["acquiredMs"] + 11000)
        calls = self.calls.read_text().splitlines()
        self.assertEqual(len(calls), 4)
        self.assertTrue(all(line.startswith("-i " + SLOT) for line in calls))
        self.assertIn("--query-compute-apps=", calls[2])

    def test_failure_overflow_and_timeout_preserve_deadlines(self):
        self.card()
        for option in ("FAIL", "HUGE", "HANG"):
            data = self.request(mode="detail", **{option: "1"})
            self.assertEqual(data["state"], "timeout" if option == "HANG" else "failed")
            self.assertEqual(data["nextMs"] - data["monoMs"], 60000 if option == "HANG" else 11000)
        self.assertEqual(len(self.calls.read_text().splitlines()), 3)

    def test_exact_deadline_and_unavailable_clock(self):
        self.card()
        with patch.object(helper, "boot_ms", side_effect=[1000, 1000, 11999, 12000, 12000]), \
                patch.object(helper, "query", return_value=["row"]) as vendor, \
                patch.dict(os.environ, QUADRANT_SYS_PATH=str(self.root)):
            def run(deadline):
                return helper.sample(str(self.stub), SLOT, "summary", deadline)
            deadline = run(0)["nextMs"]
            self.assertEqual(run(deadline)["state"], "cooldown")
            self.assertEqual(run(deadline)["state"], "fresh")
            with patch.object(helper, "boot_ms", side_effect=OSError), self.assertRaises(OSError):
                run(0)
            self.assertEqual(vendor.call_count, 2)
