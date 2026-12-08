# AIOS VMware data collection

Run the collector from a Windows PC. It creates a new VMware VM, installs Ubuntu from your Desktop ISO, records the guest during a randomized campaign, and uploads the resulting dataset to Ammar's fork.

For offline deployment to several Windows PCs, use the [portable USB kit](USB.md).

## Run from Windows PowerShell

Paste this one command into Windows PowerShell to set up the PC and run the short local smoke test:

```powershell
& { $launcher = Join-Path $env:TEMP 'Start-AIOS.ps1'; Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/Ammar-M-Eid/Data_Collection_AIOS/main/vmware/Start-AIOS.ps1' -OutFile $launcher -ErrorAction Stop; powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -SmokeTest }
```

The launcher asks for the Ubuntu Desktop ISO and output folder. It uses WinGet to install missing Git and PowerShell, provisions Ubuntu in WSL with `xorriso` and `openssl`, and clones the fork. It checks for VMware Workstation Pro and launches its signed installer if needed. If VMware is missing, download the Windows installer from Broadcom when prompted, then paste its path. Broadcom handles sign-in and license review. You can supply the installer ahead of time with `-VMwareInstaller`.

Approve Windows elevation if prompted, and finish any first-launch Ubuntu account setup in its console. If Windows needs a restart during setup, the launcher registers a one-time continuation for your next sign-in. It leaves the restart to you. Once setup is complete, it starts VMware and collects the data automatically.

Omit `-SmokeTest` for the full local campaign or use `-Publish` to attempt upload with existing Git credentials. You can pass `-IsoPath`, `-RunRoot`, or `-WslDistribution` to choose those settings directly.

## Run with Git Bash

Open **Git Bash** on Windows and run:

```bash
curl -fsSL -o run-aios.sh https://raw.githubusercontent.com/Ammar-M-Eid/Data_Collection_AIOS/main/vmware/run-aios.sh
bash run-aios.sh --smoke
```

Paste the Windows path to your Ubuntu Desktop ISO when prompted. Press Enter at the output prompt to use `AIOS-VMware` on the ISO's drive. The launcher selects an installed Ubuntu WSL distribution, installs `xorriso` and `openssl` in that distribution if needed, and clones or updates the public fork in your Windows profile. The PowerShell launcher then starts VMware, installs the Ubuntu guest, runs the trials, and copies the resulting archives to Windows. VMware Workstation, PowerShell 7.2+, Git for Windows, and an initialized Ubuntu WSL distribution are prerequisites.

Use `bash run-aios.sh` for the full campaign with local output. Use `bash run-aios.sh --publish` to attempt an upload after collection using an existing Git Credential Manager login with write access. Public cloning works anonymously. GitHub requires authenticated write access to push. The Bash launcher disables interactive Git authentication and the trial archives stay on disk if upload fails.

## PowerShell setup

- Install VMware Workstation Pro 17 or newer, PowerShell 7.2 or newer, and Git for Windows. Enable hardware virtualization on the host.
- Install an Ubuntu WSL distribution if needed. In that distribution, run `sudo apt update && sudo apt install -y xorriso openssl`. Windows uses WSL only to build the installer ISO.
- Keep `ubuntu-26.10-desktop-amd64.iso` on a local Windows disk. The VM needs internet access through VMware NAT to install its packages.
- For uploads, authenticate Git for Windows to GitHub and use an account with push access to `Ammar-M-Eid/Data_Collection_AIOS`. The fork is public. Use `-LocalOnly` for a private local run.

## Run directly from PowerShell 7

```powershell
git clone --single-branch https://github.com/Ammar-M-Eid/Data_Collection_AIOS.git
Set-Location Data_Collection_AIOS
Set-ExecutionPolicy -Scope Process Bypass
.\vmware\Run-AIOS-VM.ps1 -CheckSetup
.\vmware\Run-AIOS-VM.ps1 -SmokeTest
.\vmware\Run-AIOS-VM.ps1
```

`-CheckSetup` checks the host tools, resources, and ISO without creating a VM. `-SmokeTest` runs three short CPU trials, shows the VMware console, and saves data locally. The launcher searches for the ISO in the current folder, the repository root, and Downloads. To use a different location or a specific WSL distribution, pass the path or distribution name.

```powershell
.\vmware\Run-AIOS-VM.ps1 -IsoPath 'D:\ISOs\ubuntu-26.10-desktop-amd64.iso' -WslDistribution Ubuntu
```

The smoke test runs three trials after installation. The normal configuration runs 12 trials, about 24 minutes of sampling plus Ubuntu installation, boot, transfers, and upload. Use `-Repeats 2` for more trials, `-Seed 123` to reproduce the random choices on hosts with the same hardware limits, and `-RunRoot 'D:\AIOS-VMware'` to use another local drive. By default the run lives under `%LOCALAPPDATA%\AIOS-VMware`. The launcher caps the VM at half of host logical CPUs (up to 8), half of installed RAM (up to 12 GiB), and leaves a 3 GiB free-memory reserve at launch. It chooses a 32, 40, or 48 GiB sparse disk based on available space. The generated `VM-ONLY-autoinstall.iso` automatically partitions its target disk. Use it only in the newly created VM.

The launcher creates the shared [`aios-data` branch](https://github.com/Ammar-M-Eid/Data_Collection_AIOS/tree/aios-data/runs) on the first successful upload. Each campaign gets a folder under `runs/<run-id>`. Uploads append their own campaign folders and retry when another PC publishes first. If GitHub upload fails, verify Git authentication and retry the existing data without running VMware again.

```powershell
.\vmware\Run-AIOS-VM.ps1 -PublishRun 'D:\AIOS-VMware\<run-id>\data'
```

Campaign files stay in the run directory. If Ubuntu installation stalls, open the generated `AIOS.vmx` in VMware Workstation and check the installer console. If a VM loses responsiveness before completing a trial, the Windows host retains all archives it already downloaded and reports a timeout. The manifest may still say `running` for a run interrupted before completion.

## What the measurements mean

The [training export](TRAINING.md) produces a model-input CSV, a target CSV, and a trial index from the saved run. The Windows runner creates it locally, and the exporter also works on saved raw campaigns.

Open the [sample deadlock trial](examples/deadlock-trial/) for an example telemetry CSV, matching labels, guest hardware and service endpoints, and a walkthrough of how to align them for training.

The experiment crosses the same three lock conditions with no injected load, CPU load, bounded memory pressure, and direct disk I/O. It shuffles the combinations for each run and jitters the timing before the workload and probe. A trial records a quiet baseline, workload lead-in, a lock observation window, and recovery. Condition labels are grounded in the probe's actual lock events.

| Condition | Evidence |
| --- | --- |
| Control | Both workers finish without waiting on another worker's lock. |
| Lock stall | One worker observes an occupied lock and later acquires it when the holder releases it. |
| Application deadlock | Two threads each own a lock and each waits for the other's lock. The watchdog ends the experiment by terminating the probe subprocess. |

A resource workload may produce a low PSI signal. The manifest lists the trial's collection status and `labels.json` records measured PSI peaks. The 1% single-interval PSI marker is a quality tag for this runner. Use the repo's separate calibration workflow for sustained PSI thresholds or forecasting targets. The confirmed lock cycle is at the application level. Its guest kernel remains available to the collector.

Every trial archive contains:

- `telemetry/system_*.csv` with roughly 1 Hz CPU, memory, disk, and PSI samples, plus a matching metadata file.
- `telemetry/system_*.snapshots.jsonl.gz` with raw snapshots, including process and thread counters and wait channels where Linux exposes them.
- `labels.json` with phase boundaries, lock evidence, recovery, data quality, and the trial's outcome. The `probe_*.json` files contain additional probe evidence.
- `workload.log` with benchmark and probe diagnostics.

`manifest.json` holds the run ID, a pseudonymous machine ID tied to the run root, guest sizing, seed, repository revision, trial statuses, and SHA-256 checksums. It also includes these inventory fields:

| Field | Contents |
| --- | --- |
| `hardware` | VMware allocation requested by the launcher in vCPUs and GiB. |
| `hardware_observed` | Guest-visible CPU model and count, architecture, kernel, usable RAM and swap in KiB, and disks with capacity in bytes. |
| `guest_network` | Campaign-start inventory of private IPv4 and loopback interface addresses and locally bound TCP/UDP endpoints, including port and process name when available. Wildcard listeners use `*`, `0.0.0.0`, or `::`. |
| `inventory_unavailable` | Commands or sources that could not be read. A missing inventory result is recorded as `null`. |

Network inventory is confined to the disposable Ubuntu guest. Only RFC 1918 IPv4 and loopback addresses are recorded, along with wildcard bindings. The inventory omits host addresses, public or other non-loopback IPv6 addresses, MAC addresses, and remote peers. A bound endpoint identifies a listener inside the guest. Its presence gives no information about access through VMware NAT.

Keep the same run root on each PC so the machine ID stays stable for training splits. Align labels to telemetry using `monotonic_timestamp_ns` within the trial. Keep the manifest, condition names, probe evidence, and injected-process identifiers out of model inputs. Split whole machines or runs across training and evaluation. Include pressure-only, idle deadlock, and recovering lock stalls when evaluating false alarms. For forecasting, treat the first confirmed wait edge or cycle timestamp as the event onset and censor windows that cross an incomplete or end-of-trial boundary.

## Data to add before training

- **First, collect real runs on several PCs.** Repeat the full pressure and lock-condition matrix across hardware profiles. Check that each resource produces enough sustained PSI above its calibrated threshold, with quiet and pressure-only controls. Keep complete runs from each held-out PC together for evaluation.
- **For real application stall detection, record a progress signal.** Add timestamped request completions, queue depth, or heartbeat gaps from representative workloads. Compare healthy progress, transient stalls, and confirmed cycles. Guest CPU PSI measures scheduler contention and can rise in both healthy and deadlocked trials.
- **For deadlock forecasting, capture causal lead-up.** Add timing and ordering of lock acquisitions and waits seen before the cycle, and vary how quickly cycles develop. The controlled probe can create a cycle within milliseconds. A 1 Hz sample and scheduled launch time are insufficient evidence of a detectable 5-second precursor. Use assigned specs for run grouping and generalization checks. Keep IPs, ports, process IDs, and probe evidence out of training features.
