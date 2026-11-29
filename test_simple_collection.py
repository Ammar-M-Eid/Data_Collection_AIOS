"""Coverage for new configuration, telemetry preservation and real-memory limits."""
import csv
import gzip
import json
from pathlib import Path
import tempfile
import subprocess
import sys
import unittest
import zipfile
from unittest.mock import patch

from easy_collect import build_sessions, tracks_for
from session import observed_pressure
from system_collector import GROUPS, collect, snapshot, summary
from validate_system_data import validate
from workloads import GIB, MIB, memory_command


class SimpleCollectionTests(unittest.TestCase):
    def test_four_hour_split_and_combination_coverage(self):
        sessions = build_sessions(12, ["idle", "normal", "pressure"], ["cpu", "memory", "io", "mixed"], 4 * 3600)
        self.assertEqual(sum(s["seconds"] for s in sessions), 14400)
        self.assertEqual(len({(s["mode"], s["category"]) for s in sessions}), 12)
        self.assertEqual(sum(s["seconds"] for s in build_sessions(4, ["normal"], ["cpu"], 101)), 101)
        with self.assertRaisesRegex(ValueError, "at least 12 sessions"):
            build_sessions(4, ["idle", "normal", "pressure"], ["cpu", "memory", "io", "mixed"], 14400)
        for value in (float("nan"), float("inf"), 0, -1):
            with self.assertRaises(ValueError):
                build_sessions(4, ["normal"], ["cpu"], value)

    def test_full_plan_and_modes(self):
        self.assertEqual(sum(s["seconds"] for s in build_sessions(8, ["normal"], ["mixed"], session_seconds=900)), 7200)
        for mode in ("idle", "normal", "pressure", "varied"):
            item = {"mode": mode, "category": "mixed", "seconds": 180, "seed": 42}
            tracks = tracks_for(item, 4)
            for resource, phases in tracks.items():
                self.assertEqual(sum(p[1] for p in phases), 180)
                if mode == "idle":
                    self.assertTrue(all(not p[2] for p in phases))
                if resource == "memory":
                    self.assertTrue(all(entry["system_pressure"] for p in phases for entry in p[2]))
        with self.assertRaisesRegex(ValueError, "3 minutes"):
            build_sessions(1, ["varied"], ["cpu"], 30)

    def test_system_memory_uses_real_pages_without_low_high_limit(self):
        params = {"high_fraction": .6, "target_ratio": 1.08, "workers": 1, "system_pressure": True}
        cmd = memory_command("stress-ng", "test.scope", params, 8 * GIB, 7 * GIB, 60, "operator")
        high = int(next(c.split("=")[-1] for c in cmd if c.startswith("--property=MemoryHigh=")))
        maximum = int(next(c.split("=")[-1] for c in cmd if c.startswith("--property=MemoryMax=")))
        target = int(cmd[cmd.index("--vm-bytes") + 1])
        self.assertEqual(high, maximum)
        self.assertLessEqual(target, maximum - 32 * MIB)
        self.assertLessEqual(maximum, int(8 * GIB * .7))

    def test_collector_preserves_detailed_sources_and_sidecar(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            proc = root / "proc"
            (proc / "pressure").mkdir(parents=True)
            (proc / "net").mkdir()
            (proc / "123").mkdir()
            for resource in ("cpu", "memory", "io"):
                (proc / "pressure" / resource).write_text("some avg10=0.01 avg60=0.02 avg300=0.03 total=100\nfull avg10=0 avg60=0 avg300=0 total=1\n")
            (proc / "stat").write_text("cpu 10 0 20 100 5 0 1 0\ncpu0 10 0 20 100 5 0 1 0\nctxt 123\nprocs_running 2\n")
            (proc / "loadavg").write_text("0.1 0.2 0.3 1/50 123")
            (proc / "meminfo").write_text("MemTotal: 8000000 kB\nMemAvailable: 6000000 kB\n")
            (proc / "vmstat").write_text("pgfault 1234\npswpin 0\n")
            (proc / "diskstats").write_text("8 0 sda 1 0 8 2 3 0 16 4 0 6 7\n")
            (proc / "net/dev").write_text("header\nheader\n eth0: 100 2 0 0 0 0 0 0 200 3 0 0 0 0 0 0\n")
            (proc / "123/status").write_text("Name: test\nVmRSS: 1000 kB\n")
            sample = snapshot(GROUPS, proc, root / "sys")
            row = summary(sample)
            self.assertEqual(row["meminfo_MemAvailable"], "6000000")
            self.assertIn("cpu0", sample["cpu"]["stat"])
            self.assertEqual(json.loads(row["network_interfaces_json"])["eth0"][0], 100)
            self.assertIn("123", sample["processes"])
            self.assertEqual(row["cpu_psi_some_total_us"], "100")
            with patch("system_collector.snapshot", side_effect=lambda groups: {**sample, "monotonic_timestamp_ns": __import__("time").monotonic_ns()}), patch("system_collector.os.sysconf", return_value=4096, create=True):
                path = collect(.18, "fixture", root / "raw", interval=.04)
            report = validate(path)
            self.assertGreaterEqual(report["rows"], 2)
            with gzip.open(path.with_suffix(".snapshots.jsonl.gz"), "rt") as details:
                records = [json.loads(line) for line in details]
            self.assertEqual(len(records), report["rows"])
            self.assertEqual(records[0]["processes"]["123"]["status"], "Name: test\nVmRSS: 1000 kB\n")
            self.assertEqual(observed_pressure(path)["cpu"]["mean_stall_pct"], 0)
            metadata = json.loads(path.with_suffix(".json").read_text())
            self.assertEqual(metadata["status"], "complete")
            self.assertIn("cpu/uptime", metadata["missing_sources"])

    def test_validator_rejects_bad_time_and_counter_resets(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "bad.csv"
            for rows in (("1,2", "1,3"), ("1,2", "2,1")):
                path.write_text("monotonic_timestamp_ns,cpu_psi_some_total_us\n" + "\n".join(rows))
                with self.assertRaises(ValueError):
                    validate(path)

    def test_simulated_modes_save_observations_and_archive(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "collection"
            result = subprocess.run([sys.executable, str(Path(__file__).with_name("easy_collect.py")),
                                     "--sessions", "3", "--modes", "idle", "normal", "pressure",
                                     "--resources", "mixed", "--minutes", "1", "--simulate",
                                     "--root", str(root)], capture_output=True, text=True, timeout=40)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            state = json.loads((root / "collection_state.json").read_text())
            self.assertEqual(state["status"], "complete")
            self.assertEqual({r["mode"] for r in state["sessions"]}, {"idle", "normal", "pressure"})
            for record in state["sessions"]:
                self.assertEqual(record["validator"]["status"], "passed")
                self.assertEqual(set(record["observed_pressure"]), {"cpu", "memory", "io"})
            with zipfile.ZipFile(root / "collection_results.zip") as archive:
                self.assertIsNone(archive.testzip())
                self.assertEqual(sum(name.endswith("/system.csv") for name in archive.namelist()), 3)
                self.assertFalse(any(name.startswith("raw/") for name in archive.namelist()))


if __name__ == "__main__":
    unittest.main()
