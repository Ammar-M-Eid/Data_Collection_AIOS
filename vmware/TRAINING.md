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

`lock_state` is `normal`, `stall`, or `deadlock` for the sampled interval. Normal includes healthy activity under resource load. A stall starts at the confirmed one-way wait and ends when the blocked thread records acquisition. A deadlock starts when both waits are confirmed and ends at the start of watchdog termination. Each experiment targets the synthetic application probe. The surrounding VM continues collecting metrics. Known transitions, gaps above 1.5 seconds, and intervals after probe completion but before recovery are skipped. Incomplete trials and archives without valid evidence remain in the trial index as exclusions.

Features use only the current and preceding samples in the same trial. Disk totals cover whole disks listed in the guest hardware inventory. Rate units are in their column names. PSI percentages use the change in cumulative stall microseconds over wall time, capped at 100. Empty values represent missing counters, insufficient future coverage, or counter resets. If imputing values or scaling features, fit those transforms on the training groups only.

The future PSI targets measure CPU, memory, and I/O `some` pressure from the sample timestamp to the first available sample at least 5 seconds later. The exact duration appears in `psi_horizon_seconds` and can be up to 6.5 seconds. Gaps, resets, and trial boundaries invalidate the corresponding targets. Use the continuous percentage as a regression target, or calibrate a sustained pressure threshold using training groups. This file does not define a deadlock forecasting target.

Split by whole `machine_id` where possible and by whole `run_id` when evaluating within one machine. Keep timestamps, identifiers, workload and phase labels, network inventory, and probe evidence out of the input matrix. A low-signal resource trial may still provide valid lock-state evidence. Inspect the pressure-signal tag and class coverage before using a run to evaluate resource pressure or lock detection.
