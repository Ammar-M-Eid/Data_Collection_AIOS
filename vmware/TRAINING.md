# AIOS training export

Run the exporter against the folder containing `manifest.json` and the trial ZIPs. PowerShell 7.2 or newer is sufficient.

```powershell
pwsh -File .\vmware\Export-AIOS-Training.ps1 -DataDirectory 'A:\AIOS-Runs\<run-id>\data'
```

The VMware runner also builds this export locally at the end of collection if it has received a manifest. A stopped or partial campaign can be exported separately from its saved archives. Use `-OutputDirectory` to choose a new output location. The original archive checksums and filenames remain the reference for reproducing the export.

| File | Use |
| --- | --- |
| `features.csv` | Fixed numeric columns for model inputs. Select only `dataset.json.model_input_columns`. The row key is for joins. |
| `targets.csv` | Join on `run_id`, `trial_id`, and `sample_index`. Use `lock_state` for supervised lock detection and the three future PSI columns for resource pressure forecasting. |
| `trials.csv` | Map each numbered ZIP to its planned workload, condition, observed pressure quality, eligibility, and counts. Use `machine_id` for grouped splits. |
| `dataset.json` | Schema metadata, configured and observed VM hardware, campaign state, and missing lock classes. |
| `cpu_system.csv`, `io_system.csv`, `memory_system.csv` | One model table per resource. Use the corresponding `system_input_columns` in `resource_datasets`, with `lock_state` as the target. |
| `cpu_process.csv`, `io_process.csv`, `memory_process.csv` | Process observations aligned to those system samples. Use the corresponding `process_input_columns`, with `process_lock_state` as the target. Join on the sample key to add the resource's system readings. |

Resource tables contain that resource's trials and any no-added-load trials. Each row carries the VM's allocated vCPUs, RAM and disk size, observed RAM, guest CPU model and architecture, and machine ID. Use machine ID for grouping. Encode categorical inputs such as CPU model, architecture, and Linux process state using training data. Vary VM sizing independently of condition to test whether a relationship holds across hardware. Hardware values alone provide an association with observed outcomes.

Process inputs include RSS, process CPU tick rates, major page faults, disk activity, context switches, and thread states or futex waits where available. The process ID and process start time identify a process instance. During a confirmed stall or deadlock only the probe process receives the event label. Other processes in that interval have a blank target and should be masked during supervised training. A normal label denotes a normal sampled system interval. Probe labels support finding the involved process. An unrelated process can share its pressure symptoms. Sample or weight normal process rows by run and process so repeated background observations do not dominate training.

Check the missing-class lists and contributing trial counts in `dataset.json` before training. A header-only resource file indicates no eligible data for that resource. For more cycles, use `-DeadlockRepeats 3` or higher and select each workload. The `strong` profile increases the bounded guest load across all conditions. The lock probe creates the labeled condition under that load. Use both profiles across runs to avoid tying the condition to one pressure level.

`lock_state` is `normal`, `stall`, or `deadlock` for the sampled interval. Normal includes healthy activity under resource load. A stall starts at the confirmed one-way wait and ends when the blocked thread records acquisition. A deadlock starts when both waits are confirmed and ends at the start of watchdog termination. Each experiment targets the synthetic application probe. The surrounding VM continues collecting metrics. Known transitions, gaps above 1.5 seconds, and intervals after probe completion but before recovery are skipped. Incomplete trials and archives without valid evidence remain in the trial index as exclusions.

Features use only the current and preceding samples in the same trial. Disk totals cover whole disks listed in the guest hardware inventory. Rate units are in their column names. PSI percentages use the change in cumulative stall microseconds over wall time, capped at 100. Empty values represent missing counters, insufficient future coverage, or counter resets. If imputing values or scaling features, fit those transforms on the training groups only.

The future PSI targets measure CPU, memory, and I/O `some` pressure from the sample timestamp to the first available sample at least 5 seconds later. The exact duration appears in `psi_horizon_seconds` and can be up to 6.5 seconds. Gaps, resets, and trial boundaries invalidate the corresponding targets. Use the continuous percentage as a regression target, or calibrate a sustained pressure threshold using training groups. This file does not define a deadlock forecasting target.

Split by whole `machine_id` where possible and by whole `run_id` when evaluating within one machine. Keep timestamps, identifiers, workload and phase labels, network inventory, and probe evidence out of the input matrix. A low-signal resource trial may still provide valid lock-state evidence. Inspect the pressure-signal tag and class coverage before using a run to evaluate resource pressure or lock detection.
