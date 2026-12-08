# Portable USB kit

The USB kit uses a prepared Ubuntu virtual disk. Target PCs copy the disk to local storage, boot a fresh VMware guest, and write data to the local PC. They can collect offline. The launcher attempts to upload the results using existing GitHub write credentials and keeps a local copy if GitHub is unavailable.

## Prepare one kit

Use a Windows preparation PC with VMware Workstation, Git, PowerShell 7.2+, and an initialized Ubuntu WSL distribution with `xorriso` and `openssl`. The preparation PC needs internet access to install the packages in the Ubuntu VM. Download the official Windows x64 installers for Git for Windows, PowerShell, and VMware Workstation Pro. Broadcom may require account sign-in and license review to get its installer.

From a clean checkout of `main`, run the builder with your actual drive and installer paths:

```powershell
pwsh -NoProfile -File .\vmware\Build-AIOS-USB.ps1 `
  -UsbDrive 'D:' -IsoPath 'A:\CS Study\7th Sem\GP\ubuntu-26.10-desktop-amd64.iso' `
  -GitInstaller 'C:\Installers\Git-x64.exe' `
  -PowerShellInstaller 'C:\Installers\PowerShell-x64.msi' `
  -VMwareInstaller 'C:\Installers\VMware-workstation-full.exe'
```

The builder checks signatures and drive space, prepares a one-time template, and compresses the virtual disk, and checks the exact kit size. It smoke-tests the compressed template on the preparation PC before copying anything to the drive. It verifies the copied virtual disk and ISO by SHA-256. The finished `AIOS-USB` folder contains the original ISO, Windows installers, validated VM disk, and Git bundle for the tested revision. Use exFAT or NTFS for the kit. The large ISO does not fit on FAT32. The builder does not format or erase the USB.

## Low-memory setup

For a host that cannot free 7 GiB, use the official [Ubuntu Server 26.10 amd64 ISO](https://releases.ubuntu.com/26.10/) with `-GuestRamGiB 2 -GuestVcpus 2 -HostReserveGiB 1.5`. The launcher checks for 3.5 GiB available and records the image type in the run manifest. The Server ISO is needed for the one-time build. The resulting USB still uses its prepared virtual disk to run offline. A Desktop build uses a minimum guest allocation of 4 GiB.

## Run on another PC

The launcher asks for a data destination after startup. Enter a local folder such as `A:\AIOS-Runs` or press Enter for the default. Raw data is saved at `<destination>\<run-id>\data` and the six model tables are written inside its `training` subfolder. The destination needs capacity for the VM and the collected data.

Use the deadlock trial count to collect more confirmed lock cycles per workload. The default of one control, one stall, and three deadlocks plans five trials per workload. Select `S` for the bounded stronger pressure profile. Trial duration still adds up across all selected workloads and repeats.

Double-click **`AIOS-USB\Run-AIOS.cmd`** and choose total planned minutes or minutes per trial, repeats, workload types, guest RAM, guest vCPUs, and local-only mode. Planned workload time is minutes per trial ? selected workload types ? 3 ? repeats; setup and cleanup add time. Complete any installation or Windows elevation prompts for missing Windows prerequisites. If an installer requests a restart, double-click the same file after signing in. Target PCs use the bundled installers and VM disk. They do not need WSL or a fresh Ubuntu installation. Each PC needs hardware virtualization and enough local free space for its VM and datasets.

The launcher saves results under `%LOCALAPPDATA%\AIOS-VMware\<run-id>\data` unless you choose a different local drive. It then attempts upload to the `aios-data` branch of Ammar's fork. It uses existing credentials and does not prompt for GitHub login. No GitHub credentials are included on the USB. For a failed upload, use `Run-AIOS-VM.ps1 -PublishRun <data-folder>` from the local checkout once the machine has internet and write access.
