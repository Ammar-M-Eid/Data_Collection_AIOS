"""Simple configurable collection, using the existing supervised real workload engine."""

import argparse
from datetime import datetime
import itertools
import json
import math
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import zipfile

from aios_campaign import HERE, capture, derived_seed, host_record, io_location, machine_id, run_guardian
from cpu_runner import save_json
from session import lock
from system_collector import GROUPS
from workloads import GIB, MIB, RESOURCES, graded_schedule, read_pairs

MODES = ("idle", "normal", "pressure", "varied")
CATEGORIES = (*RESOURCES, "mixed")


def build_sessions(count, modes, resources, total_seconds=None, session_seconds=900):
    if type(count) is not int or not 1 <= count <= 10000:
        raise ValueError("Choose 1 to 10000 sessions")
    if not modes or not resources or set(modes) - set(MODES) or set(resources) - set(CATEGORIES):
        raise ValueError("Choose valid modes and workload resources")
    combinations = list(itertools.product(dict.fromkeys(modes), dict.fromkeys(resources)))
    if count < len(combinations):
        raise ValueError(f"Choose at least {len(combinations)} sessions to cover every selected mode/resource pair")
    seconds = total_seconds if total_seconds is not None else session_seconds * count
    if not math.isfinite(seconds) or not count * 10 <= seconds <= 8760 * 3600:
        raise ValueError("Allow at least 10 seconds per session and at most one year total")
    base, remainder = divmod(int(seconds), count)
    if "varied" in modes and base < 180:
        raise ValueError("Varied sessions need at least 3 minutes each for baseline, bursts and recovery")
    return [{"index": i + 1, "mode": combinations[i % len(combinations)][0],
             "category": combinations[i % len(combinations)][1],
             "seconds": base + (i < remainder)} for i in range(count)]


def tracks_for(item, cpus):
    resources = RESOURCES if item["category"] == "mixed" else (item["category"],)
    tracks = {}
    for resource in resources:
        mode, seconds = item["mode"], item["seconds"]
        if mode == "idle":
            tracks[resource] = [("idle", seconds, [])]
        elif mode == "varied":
            tracks[resource] = graded_schedule(resource, item["seed"], seconds, cpus)
            for _, _, entries in tracks[resource]:
                if resource == "memory":
                    for entry in entries:
                        entry["system_pressure"] = True
        else:
            pressure = mode == "pressure"
            if resource == "cpu":
                params = {"workers": cpus * 2 if pressure else max(1, cpus // 2),
                          "load": 100 if pressure else 30, "nice": 0}
            elif resource == "memory":
                params = {"high_fraction": .60 if pressure else .20,
                          "target_ratio": 1.08 if pressure else .8, "workers": 1,
                          "system_pressure": True}
            else:
                params = {"pattern": "randrw", "bs": "4k", "depth": 32 if pressure else 1,
                          "jobs": 2 if pressure else 1, "rate_mib": 0 if pressure else 8,
                          "seed": item["seed"] % (2 ** 32 - 1) + 1}
            tracks[resource] = [(mode, seconds, [params])]
    return tracks


def preflight(args, sessions):
    if sys.platform != "linux":
        raise ValueError("Run real collection on Linux (Ubuntu VM or a physical Linux host)")
    for resource in RESOURCES:
        if not Path(f"/proc/pressure/{resource}").is_file():
            raise ValueError(f"Linux PSI is unavailable for {resource}; enable PSI in the kernel")
    active = {r for item in sessions if item["mode"] != "idle"
              for r in (RESOURCES if item["category"] == "mixed" else (item["category"],))}
    for name in ({"stress-ng"} if active & {"cpu", "memory"} else set()) | ({"fio"} if "io" in active else set()):
        code, version = capture([name, "--version"])
        if code or not version.startswith("fio-" if name == "fio" else "stress-ng"):
            raise ValueError(f"Install the Linux {name} workload tool: sudo apt install stress-ng fio")
    if "memory" in active:
        controllers = Path("/sys/fs/cgroup/cgroup.controllers")
        if not controllers.exists() or "memory" not in controllers.read_text().split():
            raise ValueError("Memory workload requires cgroup v2 with the memory controller")
        if capture(["sudo", "-n", "true"])[0]:
            raise ValueError("Memory workloads need noninteractive sudo for systemd scopes; configure access first")
        if not shutil.which("systemd-run") or not shutil.which("runuser"):
            raise ValueError("Memory workloads require systemd-run and runuser")
        memory = read_pairs("/proc/meminfo")
        if memory["MemAvailable"] < max(512 * 1024, memory["MemTotal"] * .15):
            raise ValueError("Not enough available memory to start safely")
    args.root.mkdir(parents=True, exist_ok=True)
    args.io_dir.mkdir(parents=True, exist_ok=True)
    if shutil.disk_usage(args.root).free < GIB:
        raise ValueError("Output filesystem needs at least 1 GiB free")
    if "io" in active:
        if not io_location(args.io_dir)[2] or shutil.disk_usage(args.io_dir).free < 5 * GIB:
            raise ValueError("I/O workload requires a disk-backed directory with at least 5 GiB free")


def collect(args, sessions):
    if not args.simulate:
        preflight(args, sessions)
    args.root.mkdir(parents=True, exist_ok=True)
    with lock(args.root / ".campaign.lock"):
        if (args.root / "collection_plan.json").exists():
            raise ValueError("This output already contains a collection; choose a new output folder")
        identity = machine_id(None)
        machine = host_record(argparse.Namespace(dry_run=args.simulate, io_dir=args.io_dir, host_notes="Simple collection"), identity)
        save_json(args.root / "machine.json", machine)
        save_json(args.root / "collection_plan.json", {"sessions": sessions, "telemetry_groups": args.telemetry,
                  "simulated": args.simulate, "requested_sampling_seconds": sum(s["seconds"] for s in sessions),
                  "timing": "Sampling duration excludes workload preparation, collector startup, validation and packaging"})
        results = []
        try:
            for item in sessions:
                item = {**item, "seed": derived_seed(identity, item["index"], item["category"])}
                run_id = f"{identity}-{item['index']:03}-{item['mode']}-{item['category']}"
                tracks = tracks_for(item, machine["vcpus"])
                # Idle does not need an initialized I/O file or workload privileges.
                if item["mode"] == "idle" and "io" in tracks:
                    tracks.pop("io")
                spec = {**item, "run_id": run_id, "machine_id": identity, "profile": "custom",
                        "pilot": False, "tracks": tracks, "thresholds": {}, "cooldown": {},
                        "resource_signal": {}, "raw_only": True, "telemetry_groups": args.telemetry,
                        "dry_run": args.simulate, "root": str(args.root), "standins": str(HERE / "standins.py"),
                        "collector": str(HERE / ("standins.py" if args.simulate else "system_collector.py")),
                        "validator": str(HERE / "validate_system_data.py"), "validator_args": ["{csv}"],
                        "raw_dir": str(args.root / "raw"), "io_dir": str(args.io_dir),
                        "stress": shutil.which("stress-ng"), "fio": shutil.which("fio"),
                        "ram_bytes": machine["ram_bytes"], "io_cap_bytes": args.io_max_mib * MIB}
                print(f"Session {item['index']}/{len(sessions)}: {item['mode']} / {item['category']}, {item['seconds']} seconds", flush=True)
                record = run_guardian(spec, args.root / "runs" / run_id)
                results.append(record)
                save_json(args.root / "collection_state.json", {"sessions": results, "status": "running"})
                print(f"  {record['status']}: {record.get('error', 'telemetry saved')}", flush=True)
                if record.get("observed_pressure"):
                    print("  Measured mean PSI: " + ", ".join(
                        f"{name}={values['mean_stall_pct']:.3f}%" for name, values in record["observed_pressure"].items()), flush=True)
                if record.get("workload_limit_events"):
                    print(f"  Workload limited: {len(record['workload_limit_events'])} watchdog/worker events; inspect metadata.json", flush=True)
                if record["status"] != "complete":
                    raise RuntimeError(record.get("error", "Session did not complete"))
        finally:
            status = "complete" if len(results) == len(sessions) and all(r["status"] == "complete" for r in results) else "stopped"
            save_json(args.root / "collection_state.json", {"sessions": results, "status": status})
            archive = args.root / "collection_results.zip"
            with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as bundle:
                for path in args.root.rglob("*"):
                    if path.is_file() and path != archive and not path.name.startswith(".") and not path.is_relative_to(args.root / "raw"):
                        bundle.write(path, path.relative_to(args.root))
            print(f"Results: {archive}", flush=True)


def parser():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--sessions", type=int, default=4)
    p.add_argument("--modes", nargs="+", choices=MODES, default=["varied"])
    p.add_argument("--resources", nargs="+", choices=CATEGORIES, default=list(CATEGORIES))
    duration = p.add_mutually_exclusive_group()
    duration.add_argument("--hours", type=float, help="total sampling hours across all sessions, e.g. 4")
    duration.add_argument("--minutes", type=float, help="total sampling minutes across all sessions")
    p.add_argument("--session-minutes", type=float, default=15, help="used for full collection when no total duration is given")
    p.add_argument("--telemetry", nargs="+", choices=GROUPS, default=list(GROUPS))
    p.add_argument("--root", type=Path, default=Path("collections") / datetime.now().strftime("%Y%m%d_%H%M%S"))
    p.add_argument("--io-max-mib", type=int, default=1024)
    p.add_argument("--plan", action="store_true", help="preview without running workloads")
    p.add_argument("--simulate", action="store_true", help="software test only; generates simulated telemetry")
    return p


def main():
    p = parser()
    args = p.parse_args()
    try:
        if not 1 <= args.io_max_mib <= 4096:
            raise ValueError("I/O cap must be 1 to 4096 MiB")
        total = args.hours * 3600 if args.hours is not None else args.minutes * 60 if args.minutes is not None else None
        sessions = build_sessions(args.sessions, args.modes, args.resources, total, args.session_minutes * 60)
        args.root = args.root.expanduser().resolve()
        args.io_dir = args.root / "io_scratch"
        if args.plan:
            print(json.dumps({"sessions": sessions, "sampling_seconds": sum(s["seconds"] for s in sessions),
                              "telemetry": args.telemetry, "simulated": args.simulate}, indent=2))
        else:
            collect(args, sessions)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        p.exit(1, f"{error}\n")
    except KeyboardInterrupt:
        p.exit(130, "Stopped; partial results preserved.\n")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: signal.raise_signal(signal.SIGINT))
    main()
