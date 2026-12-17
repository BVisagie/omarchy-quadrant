"""Exercise the actual Bash stream against isolated PSI and diskstats inputs."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from .helpers import SCRIPTS


class StreamDiagnostics(unittest.TestCase):
    def test_partial_sources_keep_independent_fields(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            for script in ("gpu-policy.sh", "gpu-intel-paths.sh"):
                shutil.copy(Path(SCRIPTS) / script, root / script)
            # Redirect just these files in a private copy. Production probing
            # never consults a user-supplied procfs path.
            stream = (Path(SCRIPTS) / "quadrant-stream").read_text()
            stream = stream.replace("/proc/pressure/", "./pressure/").replace("/proc/diskstats", "./diskstats")
            (root / "stream").write_text(stream.replace("/sys/block/", "./block/"))
            (root / "pressure").mkdir()
            (root / "pressure/cpu").write_text("some avg10=0.00 avg60=2.40 avg300=0.01 total=33000\n")
            (root / "pressure/io").write_text("some avg10=3..4\nfull avg10=100.00\n")
            (root / "block/sda").mkdir(parents=True)
            (root / "diskstats").write_text("8 0 sda 80 0 640 400 20 0 160 100 0 500 500\n")

            def read_tick():
                result = subprocess.run(["bash", "stream"], cwd=root, check=True, capture_output=True,
                                        env=dict(os.environ, XDG_RUNTIME_DIR=work, QUADRANT_STREAM_TICKS="1"), timeout=10)
                return json.loads(result.stdout)

            first = read_tick()
            self.assertEqual(first["psi"], {"cs10": 0, "cs60": 2.4, "cs300": 0.01, "ms10": None, "ms60": None,
                                             "ms300": None, "mf10": None, "is10": None, "if10": 100})
            self.assertEqual(first["disk"], [{"n": "sda", "rd": 80, "rs": 640, "wr": 20, "ws": 160,
                                              "io": 500, "rt": 400, "wt": 100, "weighted": 500}])
            (root / "pressure/io").write_text("some avg10=100.01\nfull avg10=05\n")
            (root / "diskstats").write_text("8 0 sda x 0 640 400 20 0 160 -1 0 500\n")
            second = read_tick()
            self.assertIsNone(second["psi"]["is10"])
            self.assertIsNone(second["psi"]["if10"])
            for key in ("rd", "wt", "weighted"):
                self.assertIsNone(second["disk"][0][key])
