# Example CPU pressure and application deadlock trial

This synthetic sample follows the VMware collector’s output format. It shows one short trial using selected columns from the system CSV. Real trial archives also contain per-process and per-thread snapshots, collector metadata, and workload logs.

- [Telemetry CSV](system.csv) contains 25 samples at 1 Hz.
- [Trial labels](labels.json) record the phase boundaries and the two threads’ lock-wait cycle.
- [Run metadata example](manifest.example.json) shows the configured and observed VM specs, the guest’s private interface IP, and TCP/UDP listening endpoints. This is an excerpt from the run-level manifest.

## Read the trial

Use `monotonic_timestamp_ns` to align telemetry with events inside the same trial. This example expresses those timestamps in seconds below.

| Guest clock | What happened |
| --- | --- |
| 100.150 s | Baseline began after the first telemetry sample. |
| 105.380 s | CPU load started. Subsequent PSI counter increases show runnable tasks waiting for CPU. |
| 111.310 s | The probe confirmed a lock cycle. Thread 4201 was waiting on 4202, and 4202 was waiting on 4201. |
| 116.560 s | The probe process had been stopped by the experiment watchdog. |
| 117.110 s | CPU load had stopped and the recovery phase began. |
| 124.340 s | Recovery ended. |

From 112 s to 113 s, the CPU PSI `some` counter increased by 461,000 µs in 1 second. That is **46.1% CPU pressure** over the interval. The lock-cycle timestamp comes from the probe evidence in `labels.json`.

For a 5-second onset prediction target, the sample at 107 s is a positive example because the confirmed cycle begins 4.310 seconds later. Compute that target during dataset preparation. Keep the probe evidence and future samples out of the model inputs.
