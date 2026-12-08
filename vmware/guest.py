"""Run controlled lock experiments and the repository collector inside a fresh VM."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import random
import re
import signal
import subprocess
import sys
import threading
import time
import zipfile

import system_collector
from validate_system_data import validate
from workloads import MIB, MemoryWatchdog, cpu_command, fio_command, prepare_io_file, read_pairs


def write_json(path, value):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
    temp.replace(path)


def stamp():
    return {"monotonic_timestamp_ns": time.monotonic_ns(), "unix_timestamp_ns": time.time_ns()}


def inventory_command(command, parse, unavailable):
    try:
        result = subprocess.run(command, check=True, capture_output=True, text=True, timeout=5)
        return parse(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError):
        unavailable.append(command[0])
        return None


def observed_hardware(unavailable):
    cpuinfo = system_collector.read_text(Path("/proc/cpuinfo")) or ""
    model = re.search(r"^model name\s*:\s*(.+)$", cpuinfo, re.MULTILINE)
    try:
        memory = read_pairs("/proc/meminfo")
    except (OSError, ValueError):
        unavailable.append("/proc/meminfo")
        memory = {}
    disks = inventory_command(
        ["lsblk", "--json", "--bytes", "--nodeps", "--output", "NAME,TYPE,SIZE,ROTA,MODEL"],
        lambda data: [disk for disk in json.loads(data)["blockdevices"] if disk["type"] == "disk"],
        unavailable,
    )
    return {
        "architecture": platform.machine(),
        "kernel_release": platform.release(),
        "logical_cpus": os.cpu_count(),
        "cpu_model": model[1] if model else None,
        "mem_total_kib": memory.get("MemTotal"),
        "swap_total_kib": memory.get("SwapTotal"),
        "block_devices": disks,
    }


GUEST_ADDRESS_RANGES = tuple(map(ipaddress.ip_network, (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "::1/128",
)))


def guest_address(value):
    try:
        address = ipaddress.ip_address(value.split("%", 1)[0])
    except ValueError:
        return None
    if address.is_unspecified or any(address in block for block in GUEST_ADDRESS_RANGES):
        return str(address)
    return None


def interfaces(output):
    result = []
    for interface in json.loads(output):
        addresses = []
        for record in interface.get("addr_info", []):
            ip = guest_address(record["local"])
            if ip is not None:
                addresses.append({"ip": ip, "prefix_length": record["prefixlen"]})
        if addresses:
            result.append({"name": interface["ifname"], "addresses": addresses})
    return result


def listeners(output):
    result = []
    for line in output.splitlines():
        fields = line.split(maxsplit=6)
        if len(fields) < 6 or fields[0] not in {"tcp", "udp"}:
            continue
        endpoint, _, port = fields[4].rpartition(":")
        address = "*" if endpoint == "*" else guest_address(endpoint.strip("[]"))
        if address is None or not port.isascii() or not port.isdecimal():
            continue
        owners = re.findall(r'\("([\w.+@-]+)",pid=(\d+),', fields[6] if len(fields) == 7 else "")
        result.append({
            "protocol": fields[0],
            "bind_address": address,
            "port": int(port),
            "process_names": sorted({name for name, _ in owners}),
        })
    return result


def guest_network(unavailable):
    return {
        **stamp(),
        "interfaces": inventory_command(["ip", "-j", "address", "show"], interfaces, unavailable),
        "listeners": inventory_command(["ss", "-H", "-l", "-n", "-t", "-u", "-p"], listeners, unavailable),
    }


def thread_snapshot(collect_snapshot, groups):
    sample = collect_snapshot(groups)
    for pid, process in sample.get("processes", {}).items():
        tasks = Path("/proc") / pid / "task"
        try:
            process["threads"] = {
                task.name: {key: system_collector.read_text(task / key) for key in ("stat", "wchan")}
                for task in tasks.iterdir()
            }
        except OSError:
            process["threads"] = {}
    return sample


def probe(kind, folder, duration):
    """Two worker threads. A failed acquire witnesses an occupied lock."""
    first, second = threading.Lock(), threading.Lock()
    entered = threading.Barrier(2, timeout=5)
    ready = [threading.Event(), threading.Event()]
    acquired = [None, None]
    finished = [None, None]
    tids = [None, None]
    release = threading.Event()

    def worker(index, own, wanted):
        tids[index] = threading.get_native_id()
        with own:
            entered.wait()
            if kind == "control" or (kind == "stall" and index == 1):
                ready[index].set()
                release.wait()
                finished[index] = stamp()
                return
            if wanted.acquire(blocking=False):
                wanted.release()
                return
            acquired[index] = stamp()
            ready[index].set()
            with wanted:
                finished[index] = stamp()

    # A watchdog in the parent kills only this run-owned subprocess after observing the cycle.
    workers = [
        threading.Thread(target=worker, args=(0, first, second), daemon=True),
        threading.Thread(target=worker, args=(1, second, first), daemon=True),
    ]
    for thread in workers:
        thread.start()
    if not all(event.wait(5) for event in ready):
        raise RuntimeError("Probe workers did not establish the intended lock state")
    write_json(folder / "probe_observed.json", {
        **stamp(), "condition": kind, "pid": os.getpid(), "tids": tids,
        "failed_nonblocking_acquires": acquired,
        "wait_edges": [[tids[0], tids[1]], [tids[1], tids[0]]] if kind == "deadlock"
        else ([[tids[0], tids[1]]] if kind == "stall" else []),
    })
    if kind == "deadlock":
        time.sleep(duration + 20)
        raise RuntimeError("Deadlock watchdog did not terminate the probe")
    if kind == "stall":
        time.sleep(duration)
    release.set()
    for thread in workers:
        thread.join(5)
    if not all(finished):
        raise RuntimeError("Probe failed to recover")
    write_json(folder / "probe_finished.json", {**stamp(), "finished": finished})


def stop_process(process):
    if process is None or process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait(4)
    except ProcessLookupError:
        process.wait()
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(4)


def start_workload(resource, work, seconds, unit, rng, log, profile):
    if resource == "none":
        return None
    if resource == "cpu":
        command = cpu_command("/usr/bin/stress-ng", {
            "workers": min(16, os.cpu_count() * (3 if profile == "strong" else 2)),
            "load": 100 if profile == "strong" else rng.choice((85, 100)), "nice": 0,
        }, seconds)
    elif resource == "io":
        command = fio_command("/usr/bin/fio", work, work.stat().st_size, {
            "pattern": "randrw", "bs": rng.choice(("4k", "64k")), "depth": 16, "jobs": 2,
            "rate_mib": 48 if profile == "strong" else 32, "seed": rng.randrange(1, 2 ** 32),
        }, seconds)
    else:
        mem = read_pairs("/proc/meminfo")
        total = mem["MemTotal"] * 1024
        limit = min(total * 45 // 100, mem["MemAvailable"] * 1024 - total // 4)
        high = limit * (55 if profile == "strong" else 65) // 100
        if high < 128 * MIB:
            raise RuntimeError("Insufficient guest memory headroom")
        command = [
            "/usr/bin/systemd-run", "--pipe", "--wait", "--collect", f"--unit={unit}",
            "-p", "User=aios", "-p", f"MemoryHigh={high}", "-p", f"MemoryMax={limit}",
            "-p", "MemorySwapMax=0", "-p", f"RuntimeMaxSec={seconds + 5}s",
            "/usr/bin/stress-ng", "--vm", "1", "--vm-bytes", str(limit * 85 // 100),
            "--vm-keep", "--vm-method", "write64", "--timeout", f"{seconds}s",
        ]
    return subprocess.Popen(command, start_new_session=True, stdout=log, stderr=subprocess.STDOUT)


def summarize(csv_path, events):
    quality = validate(csv_path)
    peak = {r: None for r in ("cpu", "memory", "io")}
    previous = None
    with csv_path.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            now = int(row["monotonic_timestamp_ns"])
            if previous and events["load_start"]["monotonic_timestamp_ns"] <= previous[0] < now <= events["load_end"]["monotonic_timestamp_ns"]:
                for resource in peak:
                    col = f"{resource}_psi_some_total_us"
                    if row[col] and previous[1][col]:
                        value = 100_000 * (int(row[col]) - int(previous[1][col])) / (now - previous[0])
                        peak[resource] = max(peak[resource] or 0, value)
            previous = (now, row)
    quality["loaded_peak_psi_some_pct"] = peak
    return quality


def trial(folder, cfg, resource, kind, rng, scratch, trial_id):
    folder.mkdir()
    events = {}
    status = {"resource": resource, "condition": kind, "status": "incomplete", "events": events}
    raw = folder / "telemetry"
    stop = threading.Event()
    workload = child = None
    unit = f"aios-memory-{trial_id}"
    watchdog = MemoryWatchdog(os.sysconf("SC_PAGE_SIZE"))
    with ThreadPoolExecutor(max_workers=1) as pool, (folder / "workload.log").open("wb") as log:
        future = pool.submit(system_collector.collect, sum(cfg["seconds"].values()) + 70,
                             trial_id, raw, system_collector.GROUPS, 1.0, stop)

        def supervise():
            if future.done():
                future.result()
                raise RuntimeError("The collector stopped before the trial ended")
            if workload is not None and workload.poll() is not None:
                raise RuntimeError(f"{resource} workload exited early ({workload.returncode})")
            if resource == "memory" and workload is not None:
                mem = read_pairs("/proc/meminfo")
                vm = read_pairs("/proc/vmstat")
                problem = watchdog.check(mem["MemAvailable"] * 1024, mem["MemTotal"] * 1024,
                                         vm["pswpin"], time.monotonic())
                if problem:
                    raise RuntimeError(problem)

        def wait_for(seconds, predicate=None):
            deadline = time.monotonic() + seconds
            while True:
                supervise()
                if predicate is not None and predicate():
                    return True
                if time.monotonic() >= deadline:
                    return False
                time.sleep(0.2)

        try:
            if not wait_for(15, lambda: any(p.stat().st_size for p in raw.glob("*.csv"))):
                raise RuntimeError("Collector did not write its first sample")
            events["baseline_start"] = stamp()
            wait_for(cfg["seconds"]["baseline"] + rng.randint(0, 5))
            events["load_start"] = stamp()
            workload = start_workload(resource, scratch, cfg["seconds"]["lead"] +
                                      cfg["seconds"]["observe"] + 45, unit, rng, log,
                                      cfg.get("pressure_profile", "balanced"))
            wait_for(cfg["seconds"]["lead"] + rng.randint(0, 5))
            hold = cfg["seconds"]["observe"]
            child = subprocess.Popen(
                [sys.executable, __file__, "--probe", kind, str(folder), str(hold)],
                start_new_session=True, stdout=log, stderr=subprocess.STDOUT,
            )
            if not wait_for(12, lambda: (folder / "probe_observed.json").is_file() or child.poll() is not None):
                raise RuntimeError("Probe timeout")
            observed = folder / "probe_observed.json"
            if not observed.is_file():
                raise RuntimeError("Probe exited without recording lock evidence")
            events["probe_observed"] = json.loads(observed.read_text())
            wait_for(hold)
            if kind == "deadlock":
                if child.poll() is not None:
                    raise RuntimeError("Deadlock probe exited before the watchdog")
                events["deadlock_termination_requested"] = stamp()
                stop_process(child)
                events["probe_terminated"] = stamp()
            else:
                if not wait_for(5, lambda: child.poll() is not None) or child.returncode:
                    raise RuntimeError("Expected the probe to exit on its own")
                events["probe_completed"] = json.loads((folder / "probe_finished.json").read_text())
            if resource == "memory":
                subprocess.run(["systemctl", "stop", unit], check=True, timeout=15)
            stop_process(workload)
            workload = None
            events["load_end"] = events["recovery_start"] = stamp()
            wait_for(cfg["seconds"]["recovery"])
            events["recovery_end"] = stamp()
            status["status"] = "collected"
        except Exception as error:
            status["error"] = str(error)
        finally:
            try:
                stop_process(child)
                if workload is not None and resource == "memory":
                    subprocess.run(["systemctl", "stop", unit], check=False, timeout=15)
                stop_process(workload)
            finally:
                stop.set()
        try:
            csv_path = future.result()
            if status["status"] == "collected":
                quality = status["quality"] = summarize(csv_path, events)
                if not {"cpu_psi_some_total_us", "memory_psi_some_total_us", "io_psi_some_total_us"} <= set(quality["psi_counters"]):
                    raise ValueError("Required PSI counters missing")
                peak = quality["loaded_peak_psi_some_pct"].get(resource)
                status["status"] = "complete"
                status["pressure_signal"] = "not_applicable" if resource == "none" else (
                    "observed" if peak is not None and peak >= 1 else "low_signal"
                )
        except Exception as error:
            status.update(status="incomplete", error=str(error))
    write_json(folder / "labels.json", status)
    return status["status"]


def campaign(config, out):
    out.mkdir(mode=0o755)
    cfg = json.loads(config.read_text())
    manifest = {
        "schema": 1, "run_id": cfg["run_id"], "machine_id": cfg["machine_id"],
        "hardware": cfg["hardware"], "seed": cfg["seed"], "seconds": cfg["seconds"],
        "source_revision": cfg["source_revision"], "state": "running", "trials": [],
        "image_kind": cfg.get("image_kind", "desktop"),
        "host_reserve_gib": cfg.get("host_reserve_gib"),
        "repeats": cfg["repeats"],
        "deadlock_repeats": cfg.get("deadlock_repeats", cfg["repeats"]),
        "pressure_profile": cfg.get("pressure_profile", "balanced"),
    }
    manifest_path = out / "manifest.json"
    unavailable = manifest["inventory_unavailable"] = []
    manifest["hardware_observed"] = observed_hardware(unavailable)
    manifest["guest_network"] = guest_network(unavailable)
    write_json(manifest_path, manifest)
    snapshot = system_collector.snapshot
    system_collector.snapshot = lambda groups: thread_snapshot(snapshot, groups)
    rng = random.Random(cfg["seed"])
    choices = [
        (resource, condition)
        for resource in cfg["resources"]
        for condition, repeats in (
            ("control", manifest["repeats"]),
            ("stall", manifest["repeats"]),
            ("deadlock", manifest["deadlock_repeats"]),
        )
        for _ in range(repeats)
    ]
    rng.shuffle(choices)
    scratch = out / "fio-scratch"
    try:
        if "io" in cfg["resources"]:
            prepare_io_file(scratch, cap_bytes=256 * MIB)
            os.chmod(scratch, 0o600)
        for i, (resource, kind) in enumerate(choices, 1):
            name = f"trial-{i:03d}"
            directory = out / name
            result = trial(directory, cfg, resource, kind, rng, scratch, f"{cfg['run_id']}-{i}")
            archive = out / (name + ".zip")
            temp = archive.with_suffix(".tmp")
            with zipfile.ZipFile(temp, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
                for path in sorted(directory.rglob("*")):
                    if path.is_file():
                        bundle.write(path, path.relative_to(directory))
            temp.replace(archive)
            with archive.open("rb") as handle:
                digest = hashlib.file_digest(handle, "sha256").hexdigest()
            manifest["trials"].append({"archive": archive.name, "sha256": digest, "status": result,
                                       "resource": resource, "condition": kind})
            write_json(manifest_path, manifest)
        manifest["state"] = "complete" if all(t["status"] == "complete" for t in manifest["trials"]) else "partial"
    except Exception as error:
        manifest.update(state="failed", error=str(error))
        raise
    finally:
        scratch.unlink(missing_ok=True)
        write_json(manifest_path, manifest)


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--probe":
        probe(sys.argv[2], Path(sys.argv[3]), int(sys.argv[4]))
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument("config", type=Path)
        parser.add_argument("output", type=Path)
        args = parser.parse_args()
        campaign(args.config, args.output)
