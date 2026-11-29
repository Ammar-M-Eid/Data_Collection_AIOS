"""Dependency-free Linux telemetry: summary CSV plus detailed gzip JSONL snapshots."""

import argparse
import csv
import gzip
import json
import math
import os
from pathlib import Path
import platform
import signal
import socket
import sys
import threading
import time
import uuid

GROUPS = ("cpu", "memory", "io", "network", "processes", "hardware")
SOURCES = {
    "cpu": ("stat", "loadavg", "uptime", "schedstat"),
    "memory": ("meminfo", "vmstat", "buddyinfo"),
    "io": ("diskstats", "mounts", "self/mountinfo"),
    "network": ("net/dev", "net/snmp", "net/netstat", "net/sockstat", "net/sockstat6"),
}


def read_text(path):
    try:
        return Path(path).read_text(errors="replace")
    except OSError:
        return None


def snapshot(groups, proc=Path("/proc"), sysroot=Path("/sys")):
    result = {"monotonic_timestamp_ns": time.monotonic_ns(), "unix_timestamp_ns": time.time_ns()}
    for group in groups:
        if group in SOURCES:
            result[group] = {name: read_text(proc / name) for name in SOURCES[group]}
    # PSI is always retained as the campaign's measured pressure channel.
    result["psi"] = {name: read_text(proc / "pressure" / name) for name in ("cpu", "memory", "io")}
    if "processes" in groups:
        result["processes"] = {
            p.name: {name: read_text(p / name) for name in ("stat", "status", "io", "schedstat")}
            for p in proc.iterdir() if p.name.isdigit() and p.is_dir()}
    if "hardware" in groups:
        paths = [*sysroot.glob("class/thermal/thermal_zone*/temp"),
                 *sysroot.glob("class/hwmon/hwmon*/temp*_input"),
                 *sysroot.glob("devices/system/cpu/cpu*/cpufreq/scaling_cur_freq")]
        result["hardware"] = {str(p.relative_to(sysroot)): read_text(p) for p in paths}
    return result


def summary(sample, previous=None):
    row = {k: sample[k] for k in ("monotonic_timestamp_ns", "unix_timestamp_ns")}
    for resource, content in sample["psi"].items():
        values = {line.split()[0]: dict(part.split("=", 1) for part in line.split()[1:])
                  for line in (content or "").splitlines()}
        for kind in ("some", "full"):
            for field in ("total", "avg10", "avg60", "avg300"):
                row[f"{resource}_psi_{kind}_{'total_us' if field == 'total' else field}"] = values.get(kind, {}).get(field, "")
    cpu = sample.get("cpu", {})
    if cpu:
        stat = cpu.get("stat") or ""
        counters = {line.split()[0]: line.split()[1:] for line in stat.splitlines() if line.split()}
        for name in ("ctxt", "processes", "procs_running", "procs_blocked"):
            row[name] = counters.get(name, [""])[0]
        for i, name in enumerate(("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal")):
            row[f"cpu_{name}_ticks"] = counters.get("cpu", [0] * 8)[i]
        loads = (cpu.get("loadavg") or "").split()
        for index, period in enumerate((1, 5, 15)):
            row[f"load_{period}m"] = loads[index] if loads else ""
        row["cpu_busy_pct"] = ""
        if previous and previous.get("cpu"):
            old = summary(previous)
            delta = {name: int(row[f"cpu_{name}_ticks"]) - int(old[f"cpu_{name}_ticks"])
                     for name in ("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal")}
            total = sum(delta.values())
            if total > 0 and min(delta.values()) >= 0:
                row["cpu_busy_pct"] = round(100 * (total - delta["idle"] - delta["iowait"]) / total, 3)
    if "memory" in sample:
        for source in ("meminfo", "vmstat"):
            for line in (sample["memory"].get(source) or "").splitlines():
                parts = line.split()
                if len(parts) >= 2:
                    row[f"{source}_{parts[0].rstrip(':')}"] = parts[1]
    if "io" in sample:
        disks = [line.split() for line in (sample["io"].get("diskstats") or "").splitlines()]
        # Device counters remain separate: summing partitions and their parent double-counts I/O.
        row["diskstats_json"] = json.dumps({d[2]: d[3:] for d in disks if len(d) >= 14})
    if "network" in sample:
        devices = {}
        for line in (sample["network"].get("net/dev") or "").splitlines()[2:]:
            name, fields = line.split(":", 1)
            devices[name.strip()] = [int(v) for v in fields.split()]
        row["network_interfaces_json"] = json.dumps(devices)
    if "processes" in sample:
        row["process_count"] = len(sample["processes"])
    if "hardware" in sample:
        row["hardware_json"] = json.dumps(sample["hardware"])
    return row


def collect(duration, experiment_id, output, groups=GROUPS, interval=1.0, stop=None):
    if not math.isfinite(duration) or duration <= 0 or not math.isfinite(interval) or interval <= 0:
        raise ValueError("Duration and interval must be finite and positive")
    stop = stop or threading.Event()
    output.mkdir(parents=True, exist_ok=True)
    stem = "system_" + uuid.uuid4().hex
    csv_path = output / f"{stem}.csv"
    detail_path = output / f"{stem}.snapshots.jsonl.gz"
    metadata = {"experiment_id": experiment_id, "groups": list(groups), "interval_seconds": interval,
                "hostname": socket.gethostname(), "platform": platform.platform(),
                "cpu_count": os.cpu_count(), "cpuinfo": read_text("/proc/cpuinfo"),
                "kernel": read_text("/proc/version"), "clock_ticks_per_second": os.sysconf("SC_CLK_TCK"),
                "page_size_bytes": os.sysconf("SC_PAGE_SIZE"),
                "units": {"meminfo": "kB where indicated in raw snapshot", "vmstat": "kernel counters; pages where applicable",
                          "diskstats": "Linux diskstats counters, sectors are 512 bytes", "network": "Linux /proc/net/dev counters"},
                "csv": csv_path.name, "snapshots": detail_path.name, "samples": 0,
                "scope": "Current Linux kernel: VM guest when virtualized, host when run on the host",
                "missing_sources": [], "status": "running"}
    metadata_path = output / f"{stem}.json"
    metadata_path.write_text(json.dumps(metadata, indent=2))
    started = time.monotonic()
    previous = None
    missing = set()
    try:
        with csv_path.open("x", newline="", encoding="utf-8") as handle, gzip.open(detail_path, "xt", encoding="utf-8") as details:
            writer = None
            next_sample = started
            while not stop.is_set() and time.monotonic() - started < duration:
                sample = snapshot(groups)
                for group in (*SOURCES, "psi"):
                    for name, content in sample.get(group, {}).items():
                        if content is None:
                            missing.add(f"{group}/{name}")
                row = summary(sample, previous)
                if writer is None:
                    writer = csv.DictWriter(handle, fieldnames=list(row), extrasaction="ignore")
                    writer.writeheader()
                writer.writerow(row)
                handle.flush()
                details.write(json.dumps(sample, separators=(",", ":")) + "\n")
                details.flush()
                metadata["samples"] += 1
                previous = sample
                next_sample += interval
                if next_sample < time.monotonic():
                    next_sample = time.monotonic() + interval
                stop.wait(max(0, min(next_sample, started + duration) - time.monotonic()))
        metadata["status"] = "interrupted" if stop.is_set() else "complete"
    except BaseException:
        metadata["status"] = "failed"
        raise
    finally:
        metadata["elapsed_seconds"] = time.monotonic() - started
        metadata["missing_sources"] = sorted(missing)
        metadata_path.write_text(json.dumps(metadata, indent=2))
    return csv_path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--duration", type=float, required=True, help="seconds")
    parser.add_argument("--experiment-id", required=True)
    parser.add_argument("--raw-dir", type=Path, default=Path(os.environ.get("AIOS_RAW_DIR", "~/aios_data/raw")).expanduser())
    parser.add_argument("--groups", nargs="+", choices=GROUPS, default=GROUPS)
    parser.add_argument("--interval", type=float, default=1)
    args = parser.parse_args()
    if sys.platform != "linux":
        parser.error("Real telemetry collection requires Linux")
    stop = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())
    print(collect(args.duration, args.experiment_id, args.raw_dir.expanduser(), args.groups, args.interval, stop), flush=True)


if __name__ == "__main__":
    main()
