# Simple system collection

For beginner-friendly steps, a two-minute first run, four-hour GUI settings and troubleshooting, start with [START_HERE.txt](START_HERE.txt).

This version includes a desktop interface, real Linux workloads and a telemetry collector. Python 3.11+ is required. Copy this entire folder to Ubuntu (VM or physical host), then run:

```bash
sudo apt update
sudo apt install -y python3 python3-tk stress-ng fio
cd /path/to/Data_Collection_AIOS-main
python3 collector_ui.py
```

No pip packages are needed. On Windows the interface supports planning and explicitly selected simulation; real measurements and workloads run on Linux.

## Choose your collection

1. **Sessions (sections):** the number of separate recordings.
2. **Duration:** choose **Custom duration**, enter your own value and choose **seconds, minutes or hours**, or choose **Full collection (all sessions)** and enter minutes per session. Custom duration is split across the sessions. Full collection runs every requested session for your chosen length; it does not run indefinitely. There is no required four-hour duration. Preparation, collector startup, validation and saving add time beyond the sampling duration. Each session needs at least 10 seconds; varied sessions need at least 3 minutes. Total sampling is limited to one year.
3. **Conditions:** idle, normal, pressure and/or varied. Idle adds no workload; existing system activity continues. Normal applies modest synthetic load. Pressure applies stronger synthetic load. Varied includes quiet baseline, bursts and recovery.
4. **Workload resources:** CPU, memory, I/O, or mixed (all three at the same time).
5. **Telemetry:** CPU, memory, I/O, network, processes and hardware; all selected by default. These choices are independent of the resources you exercise. PSI remains included for every run.
6. **Preview plan**, then **Start collection**. **Stop and save** stops the current recording and preserves partial results. Keep the window open until cleanup finishes.

Each selected condition/resource combination gets a session before combinations repeat. For example, idle + normal + pressure and CPU + memory + I/O + mixed need at least **12 sessions**. Twelve sessions over four hours give 20 minutes per session. Four sessions over four hours give one hour each. Selecting just mixed means every non-idle session exercises all three resources.

Use a new output folder for every collection. The log shows the exact command and progress. Simulation is off by default and is explicitly marked in the plan and machine metadata. It uses fake data for software testing.

## Real load and measured pressure

CPU uses actual `stress-ng` workers; memory allocates and writes real pages; I/O uses `fio` with direct reads/writes against an initialized scratch file on disk. This is synthetic workload generation, rather than simulated telemetry. Normal and pressure describe requested load; they are **not measured ground-truth labels**. Hardware capacity, memory headroom, competing activity and storage behavior determine the observed stalls.

The new workflow does not lower `MemoryHigh` to induce artificial cgroup reclaim. It uses the scope's emergency `MemoryMax` as `MemoryHigh`, caps allocation below that limit, reserves guest memory and retains the existing low-memory/swap watchdog. A large, otherwise idle system may show little memory PSI. Inspect actual PSI and `workload_limit_events` rather than assuming pressure happened. The advanced `aios_campaign.py` workflow retains its original bounded calibration behavior.

Memory workloads require a working systemd installation, cgroup v2 memory controller and noninteractive sudo for `systemd-run` and scope cleanup via `systemctl`. Have the machine administrator configure appropriate access. `sudo -n true` must succeed; an expired credential cache can prevent unattended memory work. Idle and CPU-only runs do not require these memory privileges. I/O needs at least 5 GiB free on a disk-backed filesystem; the scratch file defaults to at most 1 GiB and is also capped at 10% of free disk. It is removed during cleanup.

The collector reads the **current Linux kernel**. In VMware this is the guest's real CPU, memory and virtual block-device activity. It cannot infer physical host saturation from guest readings. To collect physical host telemetry, run this software on the physical Linux host. Process I/O and sensor access depend on OS permissions; unreadable values remain null and missing core sources are listed in collector metadata.

## What is recorded

“All telemetry” here means all bundled telemetry groups, rather than every possible OS or application metric. It includes:

| Group | Recorded sources |
| --- | --- |
| CPU | Aggregate/per-core CPU ticks, busy %, load averages, context switches, running/blocked processes, scheduler statistics, uptime |
| Memory | Full `/proc/meminfo`, `/proc/vmstat` and buddy allocator statistics: memory, cache, swap, faults, reclaim and paging counters |
| I/O | Per-device `/proc/diskstats`, mount information; device counters stay separate to avoid partition double-counting |
| Network | Per-interface byte/packet/error/drop counters, TCP/IP statistics, socket statistics |
| Processes | Per-PID stat, status, I/O and scheduler data; inaccessible/exited processes may have null values |
| Hardware | CPU frequency and temperature sensors exposed by sysfs; absent sensors produce no readings |
| Always | Wall and monotonic timestamps; CPU/memory/I/O PSI `some`/`full` counters and available averages |

Raw snapshots preserve the full selected proc files, including per-core/per-device/per-process details. The CSV contains summaries, memory counters and JSON fields for disk/interface/sensor mappings. Detailed snapshots preserve fields that appear after the initial CSV schema. Metadata records clock tick and page sizes, source units, machine information and missing sources. Per-process collection can produce large files during long runs; monitor output disk space.

## Results

Each session under `runs/` has:

- `system.csv`: telemetry summaries, timestamps and PSI.
- `snapshots.jsonl.gz`: full selected snapshots, one JSON object per sample.
- `collector_metadata.json`: groups, units, sample count, missing sources and machine details.
- `metadata.json`: requested mode/resource, outcome, measured PSI mean/peak/total stalls, validator report and watchdog/early-exit events.
- `events.csv`, `probe.csv`, `session_spec.json` and logs: workload commands, timing and diagnostics.

`collection_plan.json`, `machine.json` and `collection_state.json` describe the overall collection. `collection_results.zip` packages the results after completion or a controlled stop. Original collector output also remains in `raw/`; the archive avoids duplicating that copy. An abrupt process kill or power loss may require manual packaging of the output folder. A stopped session is marked interrupted and can have only partial data. The simple workflow does not resume or generate training labels automatically and its ZIP is not the advanced merge format. Use `aios_campaign.py` with reviewed thresholds for calibrated labels and machine-level dataset merging.

## Command-line examples

Four hours, twelve sessions covering all idle/normal/pressure and resource combinations:

```bash
python3 easy_collect.py --sessions 12 --hours 4 \
  --modes idle normal pressure --resources cpu memory io mixed \
  --root collections/four_hours
```

Full collection, eight sessions of 15 minutes each, alternating normal/pressure mixed workloads:

```bash
python3 easy_collect.py --sessions 8 --session-minutes 15 \
  --modes normal pressure --resources mixed --root collections/full
```

Preview without starting workloads (works on Windows too):

```bash
python3 easy_collect.py --sessions 12 --hours 4 \
  --modes idle normal pressure --resources cpu memory io mixed --plan
```

Idle-only capture with all telemetry and no generated load:

```bash
python3 easy_collect.py --sessions 1 --hours 4 --modes idle --resources mixed \
  --root collections/idle
```

Record CPU/memory telemetry while applying only CPU load:

```bash
python3 easy_collect.py --sessions 1 --minutes 10 --modes normal \
  --resources cpu --telemetry cpu memory --root collections/cpu
```

Standalone telemetry, without workloads or session packaging:

```bash
python3 system_collector.py --duration 14400 --experiment-id manual-four-hours --raw-dir ./raw
```

## Verification for this update

The new planning/collector tests use Linux proc fixtures to check full source preservation, timestamp validation, gzip snapshots, observed pressure, duration allocation, mode coverage and memory command limits. Simulated subprocess runs check the session and archive path. These tests do not prove that a particular Linux host develops sustained pressure. Real stress-ng/fio execution needs acceptance testing on your Linux machine; it was not executed in the Windows development environment.
