"""Helpers emit valid JSON whatever the session locale (issue #45).

Comma-decimal locales (pt_BR, de_DE) made bash expand $EPOCHREALTIME as
`1797016978,512599`, which broke the stream JSON, jq's tonumber and the
helper envelope's float(). Turkish folds I/i outside ASCII, which broke the
[A-Za-z] binary-name checks. Each helper pins LC_ALL=C.UTF-8; these tests
compile the hostile locales into a private LOCPATH, so no root is needed.
"""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

from .helpers import SCRIPTS

LOCALES = ("de_DE", "tr_TR")
REQUIRED = os.environ.get("QUADRANT_REQUIRE_LOCALE_TESTS") == "1"
# The session shapes a helper can inherit: Omarchy's `region formats` sets
# LC_NUMERIC only; LC_ALL overrides any LC_NUMERIC=C fix; tr_TR breaks ASCII.
MODES = {
    "lc_numeric": {"LANG": "C", "LC_NUMERIC": "de_DE.UTF-8"},
    "lc_all": {"LC_ALL": "de_DE.UTF-8"},
    "turkish": {"LC_ALL": "tr_TR.UTF-8"},
}


def compile_locales(locpath: Path) -> str | None:
    localedef = shutil.which("localedef")
    if not localedef:
        return "localedef not found"
    locpath.mkdir()
    for name in LOCALES:
        # localedef exits 1 on harmless definition warnings; the bash probe
        # below is the real check that the locale loads.
        subprocess.run([localedef, "-i", name, "-f", "UTF-8", str(locpath / f"{name}.UTF-8")],
                       capture_output=True, text=True, timeout=120)
        # glibc looks the codeset up normalized (UTF-8 -> utf8).
        (locpath / f"{name}.utf8").symlink_to(f"{name}.UTF-8")
    probe = subprocess.run(["bash", "-c", 'printf %s "$EPOCHREALTIME"'], capture_output=True, text=True,
                           env=scrubbed(locpath, MODES["lc_all"]), timeout=10)
    if "," not in probe.stdout:
        return f"compiled de_DE.UTF-8 did not load (EPOCHREALTIME={probe.stdout!r}, {probe.stderr.strip()!r})"
    return None


def scrubbed(locpath: Path, mode: dict) -> dict:
    env = {k: v for k, v in os.environ.items()
           if k not in ("LANG", "LANGUAGE") and not k.startswith("LC_")}
    return dict(env, LOCPATH=str(locpath), **mode)


class HostileLocale(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.TemporaryDirectory()
        cls.root = Path(cls.work.name)
        cls.locpath = cls.root / "locales"
        problem = compile_locales(cls.locpath)
        if problem:
            cls.work.cleanup()
            if REQUIRED:
                raise AssertionError(problem)
            raise unittest.SkipTest(problem)

    @classmethod
    def tearDownClass(cls):
        cls.work.cleanup()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tmp = Path(temp.name)

    def run_helper(self, mode, args, **extra):
        # A fresh runtime dir per run: qproc.py skips a second sample within
        # 400 ms of the last one in the same directory.
        runtime = Path(tempfile.mkdtemp(dir=self.tmp))
        env = dict(scrubbed(self.locpath, MODES[mode]), XDG_RUNTIME_DIR=str(runtime), **extra)
        result = subprocess.run([str(a) for a in args], env=env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        # Also catches setlocale warnings and read -t errors hidden by `|| true`.
        self.assertEqual(result.stderr, "")
        return result.stdout

    def assertTimestamp(self, value):
        self.assertIsInstance(value, (int, float))
        self.assertNotIsInstance(value, bool)
        self.assertGreater(value, 1_000_000_000)

    def amd_device(self):
        dev = self.tmp / "sys/class/drm/card0/device"
        (dev / "power").mkdir(parents=True)
        (dev / "power/runtime_status").write_text("active\n")
        (dev / "power/control").write_text("auto\n")
        (dev / "power/autosuspend_delay_ms").write_text("5000\n")
        (dev / "gpu_busy_percent").write_text("15\n")
        return dev

    def test_stream_lines_are_json(self):
        for mode in MODES:
            with self.subTest(mode=mode):
                out = self.run_helper(mode, [Path(SCRIPTS) / "quadrant-stream", "250"],
                                      QUADRANT_STREAM_TICKS="2")
                rows = [json.loads(line) for line in out.splitlines()]
                self.assertEqual(len(rows), 2)
                for row in rows:
                    self.assertTimestamp(row["ts"])

    def test_stream_gpu_acquired_time_is_json(self):
        dev = self.amd_device()
        for mode in MODES:
            with self.subTest(mode=mode):
                out = self.run_helper(mode, [Path(SCRIPTS) / "quadrant-stream", "250", dev, "amd"],
                                      QUADRANT_STREAM_TICKS="2", QUADRANT_SYS_PATH=str(self.tmp / "sys"))
                rows = [json.loads(line) for line in out.splitlines()]
                self.assertEqual(len(rows), 2)
                for row in rows:
                    self.assertEqual(row["gpu"]["state"], "fresh")
                    self.assertTimestamp(row["gpu"]["at"])

    def test_gpu_samples_have_numeric_timestamps(self):
        amd = self.amd_device()
        intel = self.tmp / "sys/class/drm/card1/device"
        intel.mkdir(parents=True)
        (intel / "gt_cur_freq_mhz").write_text("900\n")
        for mode in MODES:
            with self.subTest(mode=mode, vendor="amd"):
                data = json.loads(self.run_helper(mode, [Path(SCRIPTS) / "gpu-stats", "sample", "amd", amd],
                                                  QUADRANT_SYS_PATH=str(self.tmp / "sys")))
                self.assertEqual(data["state"], "fresh")
                self.assertTimestamp(data["ts"])
                self.assertNotIn(",", data["sequence"])
            with self.subTest(mode=mode, vendor="intel"):
                data = json.loads(self.run_helper(mode, [Path(SCRIPTS) / "gpu-stats", "sample", "intel", intel],
                                                  QUADRANT_SYS_PATH=str(self.tmp / "sys")))
                self.assertTrue(data["ok"])
                self.assertTimestamp(data["ts"])
                self.assertIn("gt_cur_freq_mhz=900", data["payload"])

    def test_nvidia_sample_has_numeric_timestamp(self):
        # resolve_bin prefers /usr/bin over PATH, so substitute the binary
        # in a private copy as test_gpu_clocks does.
        stub = self.tmp / "nvidia-smi"
        stub.write_text("#!/bin/sh\necho '0, NVIDIA Model, Laptop, 12, 1024, 8192, 50, 35, 1800, N/A'\n")
        stub.chmod(0o755)
        source = (Path(SCRIPTS) / "gpu-stats").read_text()
        assignment = 'SMI=$(resolve_bin nvidia-smi) || fail "nvidia-smi not found"'
        self.assertEqual(source.count(assignment), 1)
        helper = self.tmp / "gpu-stats"
        helper.write_text(source.replace(assignment, "SMI=" + shlex.quote(str(stub)), 1))
        helper.chmod(0o755)
        for name in ("gpu-intel-paths.sh", "gpu-policy.sh"):
            shutil.copy(Path(SCRIPTS) / name, self.tmp / name)
        for mode in MODES:
            with self.subTest(mode=mode):
                data = json.loads(self.run_helper(mode, [helper, "sample", "nvidia", "0000:03:00.0"]))
                self.assertTrue(data["ok"])
                self.assertTimestamp(data["ts"])

    def test_process_envelopes_have_numeric_timestamps(self):
        for mode in MODES:
            for args in (["process-sample", "3"], ["process-net", "lo"]):
                with self.subTest(mode=mode, helper=args[0]):
                    data = json.loads(self.run_helper(mode, [Path(SCRIPTS) / args[0], *args[1:]]))
                    self.assertTrue(data["ok"], data)
                    self.assertTimestamp(data["ts"])

    def test_inventory_helpers_resolve_binaries(self):
        for mode in MODES:
            with self.subTest(mode=mode, helper="disk-info"):
                data = json.loads(self.run_helper(mode, [Path(SCRIPTS) / "disk-info"]))
                self.assertTrue(data["ok"], data)
            with self.subTest(mode=mode, helper="system-info"):
                data = json.loads(self.run_helper(mode, [Path(SCRIPTS) / "system-info"]))
                self.assertTrue(data["ok"], data)
                # Under tr_TR, resolve_bin rejected "ip" and "lspci" silently,
                # so ok alone would pass without the fix.
                if shutil.which("ip"):
                    self.assertTrue(data["net"]["ipPayload"])
                if shutil.which("lspci"):
                    self.assertTrue(data["lspciPayload"])


if __name__ == "__main__":
    unittest.main()
