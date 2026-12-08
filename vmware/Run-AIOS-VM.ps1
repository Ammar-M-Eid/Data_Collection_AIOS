#Requires -Version 7.2
[CmdletBinding(DefaultParameterSetName = 'Collect')]
param(
    [Parameter(ParameterSetName = 'Collect')][string]$IsoPath,
    [Parameter(ParameterSetName = 'Collect')][switch]$PrepareTemplate,
    [Parameter(ParameterSetName = 'Collect')][string]$TemplateDirectory,
    [Parameter(Mandatory, ParameterSetName = 'Publish')][string]$PublishRun,
    [Parameter(ParameterSetName = 'Collect')][string]$RunRoot = (Join-Path $env:LOCALAPPDATA 'AIOS-VMware'),
    [Parameter(ParameterSetName = 'Collect')][string]$VMwareDirectory = "${env:ProgramFiles(x86)}\VMware\VMware Workstation",
    [Parameter(ParameterSetName = 'Collect')][string]$WslDistribution,
    [Parameter(ParameterSetName = 'Collect')][ValidateSet('none','cpu','memory','io')][string[]]$Resources = @('none','cpu','memory','io'),
    [Parameter(ParameterSetName = 'Collect')][string]$ResourceList,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(2,12)][int]$GuestRamGiB,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(1.5,6)][double]$HostReserveGiB = 3,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(2,8)][int]$GuestVcpus,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(1,20)][int]$TrialMinutes,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(3,2400)][int]$RunMinutes,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(1,10)][int]$Repeats = 1,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(1,10)][int]$DeadlockRepeats = 3,
    [Parameter(ParameterSetName = 'Collect')][ValidateSet('balanced','strong')][string]$PressureProfile = 'balanced',
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(5,600)][int]$BaselineSeconds = 30,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(5,600)][int]$LeadSeconds = 25,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(5,600)][int]$ObserveSeconds = 35,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(5,600)][int]$RecoverySeconds = 25,
    [Parameter(ParameterSetName = 'Collect')][ValidateRange(10,180)][int]$InstallTimeoutMinutes = 75,
    [Parameter(ParameterSetName = 'Collect')][int]$Seed = (Get-Random),
    [Parameter(ParameterSetName = 'Collect')][switch]$CheckSetup,
    [Parameter(ParameterSetName = 'Collect')][switch]$SmokeTest,
    [Parameter(ParameterSetName = 'Collect')][switch]$LocalOnly,
    [Parameter(ParameterSetName = 'Collect')][switch]$ShowVM
)

$ErrorActionPreference = 'Stop'
$remote = 'https://github.com/Ammar-M-Eid/Data_Collection_AIOS.git'
$dataBranch = 'aios-data'

function Invoke-Tool {
    param(
        [string]$Exe, [string[]]$Arguments, [int]$Timeout = 60,
        [switch]$AllowFailure, [switch]$QuietErrors, [switch]$NoCapture, [string]$InputText
    )
    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = !$NoCapture
    $start.RedirectStandardError = !$NoCapture
    $start.RedirectStandardInput = $PSBoundParameters.ContainsKey('InputText')
    if (!$NoCapture) {
        $start.StandardOutputEncoding = [Text.Encoding]::UTF8
        $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    }
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        if (!$NoCapture) {
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
        }
        if ($start.RedirectStandardInput) {
            $process.StandardInput.WriteLine($InputText)
            $process.StandardInput.Close()
        }
        if (!$process.WaitForExit($Timeout * 1000)) {
            # Stop only the command client. VMware power is managed separately.
            $process.Kill()
            if ($AllowFailure) { return @{ Code = -1; Out = ''; Err = "Timed out after $Timeout seconds" } }
            throw "$(Split-Path -Leaf $Exe) timed out after $Timeout seconds."
        }
        $out = if ($NoCapture) { '' } else { $stdout.GetAwaiter().GetResult().Trim() }
        $err = if ($NoCapture) { '' } else { $stderr.GetAwaiter().GetResult().Trim() }
        if ($process.ExitCode -ne 0 -and !$AllowFailure) {
            $details = if ($QuietErrors) { 'See the VMware console for guest status.' } else { "$out $err".Trim() }
            throw "$(Split-Path -Leaf $Exe) exited with code $($process.ExitCode). $details"
        }
        return @{ Code = $process.ExitCode; Out = $out; Err = $err }
    } finally {
        $process.Dispose()
    }
}

function Write-LF([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, ($Text -replace "`r`n", "`n") + "`n", [Text.UTF8Encoding]::new($false))
}

function Publish-Run([string]$Data) {
    $git = (Get-Command git.exe).Source
    $manifest = Get-Content -LiteralPath (Join-Path $Data 'manifest.json') -Raw | ConvertFrom-Json
    if ($manifest.run_id -cnotmatch '^\d{8}t\d{6}z-[a-f0-9]{12}$' -or !$manifest.trials.Count) {
        throw 'The manifest has no publishable campaign.'
    }
    # Keep Git's staging repository on the Windows profile drive. Collection
    # data may live on a filesystem that does not record Windows ownership.
    $stagingRoot = (Resolve-Path -LiteralPath $env:LOCALAPPDATA).Path
    $repo = Join-Path $stagingRoot ('aios-publish-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $repo | Out-Null
    try {
        $runPath = "runs/$($manifest.run_id)"
        $bundle = Join-Path $repo $runPath
        New-Item -ItemType Directory -Path $bundle -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $Data 'manifest.json') -Destination $bundle
        foreach ($trial in $manifest.trials) {
            if ($trial.archive -cnotmatch '^trial-\d{3}\.zip$') { throw 'Invalid archive filename in manifest.' }
            $path = Join-Path $Data $trial.archive
            if ((Get-Item -LiteralPath $path).Length -gt 95MB) { throw "Archive exceeds 95 MiB: $path" }
            if ((Get-FileHash -LiteralPath $path).Hash -ne $trial.sha256) { throw "Archive checksum mismatch: $path" }
            Copy-Item -LiteralPath $path -Destination $bundle
        }
        Invoke-Tool $git @('-C',$repo,'init','--quiet','--template=') | Out-Null
        Invoke-Tool $git @('-C',$repo,'remote','add','origin',$remote) | Out-Null
        Invoke-Tool $git @('-C',$repo,'config','remote.origin.promisor','true') | Out-Null
        Invoke-Tool $git @('-C',$repo,'config','remote.origin.partialclonefilter','blob:none') | Out-Null
        $ref = "refs/heads/$dataBranch"
        $identity = @('-C',$repo,'-c','user.name=AIOS Data Collector','-c',
                      'user.email=aios-collector@users.noreply.github.com','-c','commit.gpgSign=false')
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            $existing = Invoke-Tool $git @('-C',$repo,'ls-remote','--heads','origin',$ref)
            $parent = @()
            if ($existing.Out) {
                # Import the current tree into the index without checking out historical archives.
                Invoke-Tool $git @('-C',$repo,'fetch','--quiet','--depth=1','--filter=blob:none','origin',$ref) -Timeout 600 | Out-Null
                $base = (Invoke-Tool $git @('-C',$repo,'rev-parse','FETCH_HEAD')).Out
                Invoke-Tool $git @('-C',$repo,'read-tree',$base) | Out-Null
                $parent = @('-p',$base)
            } else {
                Invoke-Tool $git @('-C',$repo,'read-tree','--empty') | Out-Null
            }
            # Replacing the index entries for this run makes repeated publishes comparable
            # while preserving every other campaign path verbatim.
            Invoke-Tool $git @('-C',$repo,'rm','--cached','-r','-f','--ignore-unmatch','--',$runPath) | Out-Null
            Invoke-Tool $git @('-C',$repo,'add','--force','--',$runPath) | Out-Null
            $tree = (Invoke-Tool $git @('-C',$repo,'write-tree')).Out
            if ($parent.Count) {
                $previousTree = (Invoke-Tool $git @('-C',$repo,'rev-parse',"${base}^{tree}")).Out
                if ($tree -eq $previousTree) { break }
                $prior = (Invoke-Tool $git @('-C',$repo,'ls-tree',$base,'--',$runPath)).Out
                if ($prior) { throw "This run already exists in $dataBranch with different data." }
            }
            $commit = (Invoke-Tool $git ($identity + @('commit-tree',$tree) + $parent +
                       @('-m',"Collect $($manifest.run_id)"))).Out
            $push = Invoke-Tool $git @('-C',$repo,'push','--porcelain','origin',"${commit}:$ref") -Timeout 900 -AllowFailure
            if ($push.Code -eq 0) { break }
            $updated = Invoke-Tool $git @('-C',$repo,'ls-remote','--heads','origin',$ref)
            if ($updated.Out -eq $existing.Out -or $attempt -eq 4) {
                throw "GitHub upload failed. Check push access or retry with -PublishRun. $($push.Out) $($push.Err)"
            }
            Start-Sleep -Milliseconds (Get-Random -Minimum 250 -Maximum 1250)
        }
        Write-Host "Published https://github.com/Ammar-M-Eid/Data_Collection_AIOS/tree/$dataBranch/$runPath"
    } finally {
        $resolvedRepo = (Resolve-Path -LiteralPath $repo).Path
        if ((Split-Path -Parent $resolvedRepo) -eq $stagingRoot -and
            (Split-Path -Leaf $resolvedRepo) -match '^aios-publish-[a-f0-9]{32}$') {
            Remove-Item -LiteralPath $resolvedRepo -Recurse -Force
        }
    }
}

if ($PSCmdlet.ParameterSetName -eq 'Publish') {
    Publish-Run (Resolve-Path -LiteralPath $PublishRun).Path
    return
}

if ($ResourceList) {
    if ($PSBoundParameters.ContainsKey('Resources')) { throw 'Use either -Resources or -ResourceList.' }
    $Resources = @($ResourceList.Split(',') | ForEach-Object { $_.Trim().ToLowerInvariant() } | Select-Object -Unique)
    if (!$Resources.Count -or @($Resources | Where-Object { $_ -notin @('none','cpu','memory','io') }).Count) {
        throw 'Choose resources from none,cpu,memory,io.'
    }
}
if ($SmokeTest) {
    if (!$ResourceList -and !$PSBoundParameters.ContainsKey('Resources')) { $Resources = @('cpu') }
    if (!$TrialMinutes -and !$PSBoundParameters.ContainsKey('BaselineSeconds')) { $BaselineSeconds = 8 }
    if (!$TrialMinutes -and !$PSBoundParameters.ContainsKey('LeadSeconds')) { $LeadSeconds = 8 }
    if (!$TrialMinutes -and !$PSBoundParameters.ContainsKey('ObserveSeconds')) { $ObserveSeconds = 8 }
    if (!$TrialMinutes -and !$PSBoundParameters.ContainsKey('RecoverySeconds')) { $RecoverySeconds = 8 }
    $LocalOnly = $true
    $ShowVM = $true
    if (!$PSBoundParameters.ContainsKey('DeadlockRepeats')) { $DeadlockRepeats = $Repeats }
}
if ($TrialMinutes -and $RunMinutes) { throw 'Use either -TrialMinutes or -RunMinutes.' }
if ($TrialMinutes -or $RunMinutes) {
    foreach ($phase in @('BaselineSeconds','LeadSeconds','ObserveSeconds','RecoverySeconds')) {
        if ($PSBoundParameters.ContainsKey($phase)) { throw 'Use a duration option or the individual phase durations.' }
    }
    if ($RunMinutes) {
        $plannedTrials = @($Resources | Select-Object -Unique).Count * (2 * $Repeats + $DeadlockRepeats)
        $nominalSeconds = [int][math]::Floor($RunMinutes * 60 / $plannedTrials)
        if ($nominalSeconds -lt 60 -or $nominalSeconds -gt 1200) {
            throw "Choose $plannedTrials to $($plannedTrials * 20) total minutes for $plannedTrials trials."
        }
    } else {
        $nominalSeconds = $TrialMinutes * 60
    }
    $BaselineSeconds = [int][math]::Floor($nominalSeconds * 0.25)
    $LeadSeconds = [int][math]::Floor($nominalSeconds * 0.20)
    $ObserveSeconds = [int][math]::Floor($nominalSeconds * 0.35)
    $RecoverySeconds = $nominalSeconds - $BaselineSeconds - $LeadSeconds - $ObserveSeconds
}
if ($TemplateDirectory -and ($IsoPath -or $PrepareTemplate)) { throw 'Choose either a template directory or ISO setup.' }
if (!$TemplateDirectory -and !$IsoPath) {
    $isoName = 'ubuntu-26.10-desktop-amd64.iso'
    $folders = @((Get-Location).Path, (Split-Path -Parent $PSScriptRoot), (Join-Path $env:USERPROFILE 'Downloads'))
    $candidates = @($folders | ForEach-Object { Join-Path $_ $isoName } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        ForEach-Object { (Resolve-Path -LiteralPath $_).Path } | Select-Object -Unique)
    if ($candidates.Count -ne 1) {
        throw "Found $($candidates.Count) matching Ubuntu ISOs in the current folder, repository root, and Downloads. Pass -IsoPath with the file to use."
    }
    $IsoPath = $candidates[0]
}
$root = [IO.Path]::GetFullPath($RunRoot)
if ($root -notmatch '^[A-Za-z]:\\') { throw 'Use a local Windows drive for the run directory.' }
$vmrun = Join-Path $VMwareDirectory 'vmrun.exe'
$vdisk = Join-Path $VMwareDirectory 'vmware-vdiskmanager.exe'
foreach ($file in @($vmrun, $vdisk)) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "VMware tool not found: $file" }
}
$git = (Get-Command git.exe).Source
$base = Split-Path -Parent $PSScriptRoot
$revision = (Invoke-Tool $git @('-C',$base,'rev-parse','HEAD')).Out
$minimumRamGiB = 4
$imageKind = 'desktop'
if ($TemplateDirectory) {
    $template = (Resolve-Path -LiteralPath $TemplateDirectory).Path
    $templateDisk = Join-Path $template 'guest.vmdk'
    $templateSpec = Get-Content -LiteralPath (Join-Path $template 'template.json') -Raw | ConvertFrom-Json
    $compressed = [bool]$templateSpec.archive_sha256
    if ($compressed) { $templateDisk += '.gz' }
    if ($templateSpec.image_kind -ceq 'server') {
        $imageKind = 'server'
        $minimumRamGiB = 2
    }
    if ($templateSpec.schema -ne 1 -or $templateSpec.disk_gib -notin @(32,40,48) -or
        $templateSpec.source_revision -cne $revision -or !(Test-Path -LiteralPath $templateDisk -PathType Leaf)) {
        throw 'The template disk and metadata must come from this version of the bundled Git checkout.'
    }
} else {
    $iso = (Resolve-Path -LiteralPath $IsoPath).Path
    if (!(Test-Path -LiteralPath $iso -PathType Leaf) -or [IO.Path]::GetExtension($iso) -ne '.iso' -or
        $iso -notmatch '^[A-Za-z]:\\') { throw 'Supply an Ubuntu Desktop amd64 ISO on a local Windows drive.' }
    if ([IO.Path]::GetFileName($iso) -match 'live-server-amd64\.iso$') {
        $imageKind = 'server'
        $minimumRamGiB = 2
    }
    $wsl = (Get-Command wsl.exe).Source
    $wslArgs = @(if ($WslDistribution) { '--distribution'; $WslDistribution }; '--exec')
    try {
        Invoke-Tool $wsl ($wslArgs + @('xorriso','-version')) | Out-Null
        Invoke-Tool $wsl ($wslArgs + @('openssl','version')) | Out-Null
    } catch {
        throw "WSL requires a working Ubuntu distribution with xorriso and openssl. $_"
    }
}
function Linux-Path([string]$Path) {
    (Invoke-Tool $wsl ($wslArgs + @('wslpath','-a','-u',$Path))).Out
}

$computer = Get-CimInstance Win32_ComputerSystem
$os = Get-CimInstance Win32_OperatingSystem
$cpuCap = [math]::Min(8, [math]::Floor($computer.NumberOfLogicalProcessors / 2))
$totalRamGiB = [double]$computer.TotalPhysicalMemory / 1GB
$freeRamGiB = ([double]$os.FreePhysicalMemory * 1KB) / 1GB
$ramCap = [int][math]::Floor([math]::Min(12.0, [math]::Min($totalRamGiB / 2.0, $freeRamGiB - $HostReserveGiB)))
if ($cpuCap -lt 2) { throw 'This run needs at least four logical host CPUs.' }
if ($GuestVcpus -gt $cpuCap) { throw "This host can assign at most $cpuCap vCPUs. Choose a lower -GuestVcpus." }
if (!$GuestRamGiB) { $requiredGuestRamGiB = $minimumRamGiB } else { $requiredGuestRamGiB = $GuestRamGiB }
if ($requiredGuestRamGiB -lt $minimumRamGiB) {
    throw "The $imageKind image requires a guest allocation of at least $minimumRamGiB GiB in this launcher."
}
if ($ramCap -lt $requiredGuestRamGiB) {
    throw ('Available host RAM is {0:N2} GiB. This {1} run needs {2:N2} GiB available ({3} GiB guest plus {4} GiB host reserve). The guest is also capped at half of installed RAM.' -f $freeRamGiB, $imageKind, ($requiredGuestRamGiB + $HostReserveGiB), $requiredGuestRamGiB, $HostReserveGiB)
}
$drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($root))
$diskChoices = if ($TemplateDirectory) {
    @($templateSpec.disk_gib | Where-Object { $drive.AvailableFreeSpace -ge ($_ * 1GB + 8GB) })
} else {
    $candidates = if ($PrepareTemplate) { @(32) } else { @(32,40,48) }
    @($candidates | Where-Object { $drive.AvailableFreeSpace -ge ($_ * 1GB + (Get-Item -LiteralPath $iso).Length + 8GB) })
}
$diskChoices = @($diskChoices | Where-Object { $_ })
if (!$diskChoices.Count) {
    $needed = if ($TemplateDirectory) { ($templateSpec.disk_gib + 8) * 1GB } else { 40GB + (Get-Item -LiteralPath $iso).Length }
    throw ('The run drive {0} has {1:N2} GiB free and needs at least {2:N2} GiB. Choose a local run folder on a drive with more space.' -f $drive.Name, ($drive.AvailableFreeSpace / 1GB), ($needed / 1GB))
}
$rng = [Random]::new($Seed)
$hardware = @{
    vcpus = if ($GuestVcpus) { $GuestVcpus } else { $rng.Next(2, $cpuCap + 1) }
    ram_gib = if ($GuestRamGiB) { $GuestRamGiB } else { $rng.Next($minimumRamGiB, $ramCap + 1) }
    disk_gib = $diskChoices[$rng.Next($diskChoices.Count)]
}
if ($CheckSetup) {
    if (!$TemplateDirectory) {
        $isoLinux = Linux-Path $iso
        Invoke-Tool $wsl ($wslArgs + @('xorriso','-abort_on','FAILURE','-indev',$isoLinux,'-ls','/casper/vmlinuz','/casper/initrd','--')) -Timeout 120 | Out-Null
    }
    Invoke-Tool $vmrun @('-T','ws','list') | Out-Null
    Write-Host "Setup passed. Planned VM: $($hardware.vcpus) vCPUs, $($hardware.ram_gib) GiB RAM, $($hardware.disk_gib) GiB disk."
    return
}
$id = [DateTime]::UtcNow.ToString("yyyyMMdd't'HHmmss'z'") + '-' + [guid]::NewGuid().ToString('N').Substring(0,12)
$run = Join-Path $root $id
$data = Join-Path $run 'data'
$stage = Join-Path $run 'installer'
$payload = Join-Path $stage 'aios'
New-Item -ItemType Directory -Force -Path $root | Out-Null
$machine = Join-Path $root 'machine-id.txt'
if (!(Test-Path -LiteralPath $machine)) {
    try {
        $marker = [IO.File]::Open($machine, 'CreateNew', 'Write', 'None')
        try { $marker.Write([guid]::NewGuid().ToByteArray()) } finally { $marker.Dispose() }
    } catch [IO.IOException] {
        if (!(Test-Path -LiteralPath $machine)) { throw }
    }
}
$machineId = [guid]::new([IO.File]::ReadAllBytes($machine)).ToString('N')
New-Item -ItemType Directory -Path $run | Out-Null
New-Item -ItemType Directory -Force -Path $data,$payload | Out-Null
$resources = @($Resources | Select-Object -Unique)
$seconds = @{ baseline = $BaselineSeconds; lead = $LeadSeconds; observe = $ObserveSeconds; recovery = $RecoverySeconds }
$config = @{
    run_id = $id; machine_id = $machineId; hardware = $hardware; seed = $Seed
    source_revision = $revision; resources = $resources; repeats = $Repeats; deadlock_repeats = $DeadlockRepeats
    pressure_profile = $PressureProfile.ToLowerInvariant(); seconds = $seconds
    image_kind = $imageKind; host_reserve_gib = $HostReserveGiB
}
$trialCount = $resources.Count * (2 * $Repeats + $DeadlockRepeats)
$runBudget = $trialCount * ($BaselineSeconds + $LeadSeconds + $ObserveSeconds + $RecoverySeconds + 100) + 120
$password = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$yaml = Join-Path $stage 'autoinstall.yaml'
$guestInfo = ''
if ($TemplateDirectory) {
    $packet = @{ config = $config; guest_password = $password }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress -InputObject $packet -Depth 6)))
    $guestInfo = "guestinfo.aios_run = `"$encoded`""
} else {
    Write-LF (Join-Path $payload 'config.json') (ConvertTo-Json -InputObject $config -Depth 5)
    foreach ($name in @('system_collector.py','validate_system_data.py','workloads.py','cpu_runner.py')) {
        Copy-Item -LiteralPath (Join-Path $base $name) -Destination $payload
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'guest.py') -Destination $payload
    $hash = (Invoke-Tool $wsl ($wslArgs + @('openssl','passwd','-6','-stdin')) -InputText $password).Out
    if (!$hash.StartsWith('$6$')) { throw 'Could not generate an Ubuntu guest password hash.' }
    $guestEntry = '/usr/bin/python3 /opt/aios/guest.py /opt/aios/config.json /var/lib/aios-campaign'
    $accountSetup = ''
    if ($PrepareTemplate) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'template_boot.py') -Destination $payload
        $guestEntry = '/usr/bin/python3 /opt/aios/template_boot.py'
        $accountSetup = "    - curtin in-target --target=/target -- /usr/sbin/usermod -G '' -L aios"
        $runBudget = 48 * 3600
    }
    Write-LF $yaml @"
autoinstall:
  version: 1
  refresh-installer:
    update: false
  early-commands:
    - touch /run/casper-no-prompt
  locale: en_US.UTF-8
  keyboard:
    layout: us
  identity:
    hostname: aios-guest
    username: aios
    password: '$hash'
  storage:
    layout:
      name: direct
  packages:
    - open-vm-tools
    - iproute2
    - stress-ng
    - fio
  shutdown: poweroff
  late-commands:
    - mkdir -p /target/opt/aios
    - cp -r /cdrom/aios/. /target/opt/aios/
    - cp /target/opt/aios/aios-collector.service /target/etc/systemd/system/
    - curtin in-target --target=/target -- systemctl enable aios-collector.service
$accountSetup
"@
    Write-LF (Join-Path $payload 'aios-collector.service') @"
[Unit]
Description=AIOS VMware collection
Wants=network-online.target
After=network-online.target open-vm-tools.service
ConditionPathExists=!/var/lib/aios-campaign/manifest.json

[Service]
Type=exec
ExecStart=$guestEntry
RuntimeMaxSec=$runBudget
TimeoutStopSec=20
UMask=0022

[Install]
WantedBy=multi-user.target
"@
    $grub = Join-Path $stage 'grub.cfg'
    Write-LF $grub @'
set default=0
set timeout=1
menuentry "Install Ubuntu for the AIOS collection VM" {
    linux /casper/vmlinuz autoinstall fsck.mode=skip ---
    initrd /casper/initrd
}
'@
}
$modified = Join-Path $run 'VM-ONLY-autoinstall.iso'
$vmx = Join-Path $run 'AIOS.vmx'
$vmdk = Join-Path $run 'guest.vmdk'
$mode = if ($ShowVM) { 'gui' } else { 'nogui' }
$hostArgs = @('-T','ws')
$guestArgs = $hostArgs + @('-gu','aios','-gp',$password)

function Write-VMX([bool]$Installer) {
    $boot = if ($Installer) { 'cdrom,hdd' } else { 'hdd' }
    $cd = if ($Installer) { 'TRUE' } else { 'FALSE' }
    $extra = if ($Installer) {
        "sata0:1.fileName = `"VM-ONLY-autoinstall.iso`"`nsata0:1.deviceType = `"cdrom-image`""
    } else { '' }
    # Use the PCI adapter because this VMX does not define PCIe root ports.
    Write-LF $vmx @"
.encoding = "UTF-8"
config.version = "8"
virtualHW.version = "20"
displayName = "AIOS $id"
guestOS = "ubuntu-64"
firmware = "bios"
bios.bootOrder = "$boot"
numvcpus = "$($hardware.vcpus)"
memsize = "$($hardware.ram_gib * 1024)"
sata0.present = "TRUE"
sata0:0.present = "TRUE"
sata0:0.fileName = "guest.vmdk"
sata0:0.deviceType = "disk"
sata0:1.present = "$cd"
$extra
ethernet0.present = "TRUE"
ethernet0.connectionType = "nat"
ethernet0.virtualDev = "e1000"
ethernet0.addressType = "generated"
usb.present = "FALSE"
sound.present = "FALSE"
floppy0.present = "FALSE"
mks.enable3d = "FALSE"
$guestInfo
isolation.tools.copy.disable = "TRUE"
isolation.tools.paste.disable = "TRUE"
isolation.tools.dnd.disable = "TRUE"
"@
}

Write-Host "Campaign $id | $($hardware.vcpus) vCPUs, $($hardware.ram_gib) GiB RAM, $($hardware.disk_gib) GiB disk"
Write-Host "Run folder $run"
if (!$PrepareTemplate) {
    $secondsPerTrial = $BaselineSeconds + $LeadSeconds + $ObserveSeconds + $RecoverySeconds
    Write-Host "$trialCount trials at $secondsPerTrial seconds of planned phases each. Setup, cleanup, and upload add time."
}
try {
    if ($TemplateDirectory) {
        Write-Host 'Copying the USB template disk to this PC.'
        if ($compressed) {
            if ((Get-FileHash -LiteralPath $templateDisk).Hash -cne $templateSpec.archive_sha256) {
                throw 'The compressed USB template failed its SHA-256 check.'
            }
            $source = [IO.File]::OpenRead($templateDisk)
            try {
                $archive = [IO.Compression.GZipStream]::new($source, [IO.Compression.CompressionMode]::Decompress, $true)
                try {
                    $targetDisk = [IO.File]::Open($vmdk, [IO.FileMode]::CreateNew)
                    try { $archive.CopyTo($targetDisk, 1MB) } finally { $targetDisk.Dispose() }
                } finally { $archive.Dispose() }
            } finally { $source.Dispose() }
        } else {
            Copy-Item -LiteralPath $templateDisk -Destination $vmdk
        }
        Write-VMX $false
    } else {
        Write-Host 'Preparing the VM installer from the supplied ISO.'
        $sourceIso = Linux-Path $iso
        $targetIso = Linux-Path $modified
        Invoke-Tool $wsl ($wslArgs + @('xorriso','-abort_on','FAILURE','-indev',$sourceIso,'-ls','/casper/vmlinuz','/casper/initrd','--')) -Timeout 120 | Out-Null
        Invoke-Tool $wsl ($wslArgs + @(
            'xorriso','-abort_on','FAILURE','-indev',$sourceIso,'-outdev',$targetIso,
            '-overwrite','on','-map',(Linux-Path $grub),'/boot/grub/grub.cfg',
            '-map',(Linux-Path $yaml),'/autoinstall.yaml','-map',(Linux-Path $payload),'/aios',
            '-boot_image','any','replay','-commit','-end'
        )) -Timeout 1800 | Out-Null
        Invoke-Tool $vdisk @('-c','-s',"$($hardware.disk_gib)GB",'-a','lsilogic','-t','0',$vmdk) -Timeout 180 | Out-Null
        Write-VMX $true
        Invoke-Tool $vmrun ($hostArgs + @('start',$vmx,$mode)) -Timeout 120 -NoCapture | Out-Null
        Write-Host 'Installing Ubuntu and benchmark packages in the new virtual disk.'
        $install = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $running = (Invoke-Tool $vmrun ($hostArgs + @('list'))).Out -split '\r?\n'
            if ($running -notcontains $vmx) { break }
            if ($install.Elapsed.TotalMinutes -gt $InstallTimeoutMinutes) { throw 'Ubuntu installation timed out. Inspect the VMware console.' }
            Start-Sleep -Seconds 8
        }
        # Preserve VMware-generated machine identity and NIC settings from the installer boot.
        $vmxText = Get-Content -LiteralPath $vmx -Raw
        $vmxText = $vmxText -replace '(?m)^sata0:1\.present\s*=.*$', 'sata0:1.present = "FALSE"'
        $vmxText = $vmxText -replace '(?m)^sata0:1\.(fileName|deviceType)\s*=.*\r?\n?', ''
        $vmxText = $vmxText -replace '(?m)^bios\.bootOrder\s*=.*$', 'bios.bootOrder = "hdd"'
        Write-LF $vmx $vmxText
        if ($PrepareTemplate) {
            Write-LF (Join-Path $run 'template.json') (ConvertTo-Json @{
                schema = 1; disk_gib = $hardware.disk_gib; source_revision = $revision
                image_kind = $imageKind; default_host_reserve_gib = $HostReserveGiB
            })
            Write-Host "Template ready to validate: $run"
            return
        }
    }
    # The VMware UI can inherit redirected pipes and keep them open after vmrun exits.
    Write-Host 'Starting the collection VM.'
    Invoke-Tool $vmrun ($hostArgs + @('start',$vmx,$mode)) -Timeout 120 -NoCapture | Out-Null
    Write-Host 'Collecting in Ubuntu. Completed trials are copied as they become available.'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $manifestFile = Join-Path $data 'manifest.json'
    $incoming = Join-Path $data 'manifest.incoming'
    $guestOut = '/var/lib/aios-campaign'
    $copied = @{}
    while ($true) {
        $transfer = Invoke-Tool $vmrun ($guestArgs + @('copyFileFromGuestToHost',$vmx,"$guestOut/manifest.json",$incoming)) -Timeout 25 -AllowFailure
        if ($transfer.Code -eq 0) {
            $manifest = Get-Content -LiteralPath $incoming -Raw | ConvertFrom-Json
            if ($manifest.run_id -cne $id) { throw 'Guest manifest has an unexpected campaign ID.' }
            $ready = $true
            foreach ($trial in $manifest.trials) {
                if ($trial.archive -cnotmatch '^trial-\d{3}\.zip$') { throw 'Invalid archive filename from guest.' }
                if (!$copied.ContainsKey($trial.archive)) {
                    $dest = Join-Path $data $trial.archive
                    $zip = Invoke-Tool $vmrun ($guestArgs + @('copyFileFromGuestToHost',$vmx,"$guestOut/$($trial.archive)","$dest.part")) -Timeout 180 -AllowFailure
                    if ($zip.Code -ne 0 -or (Get-FileHash -LiteralPath "$dest.part").Hash -ne $trial.sha256) {
                        $ready = $false
                        break
                    }
                    Move-Item -LiteralPath "$dest.part" -Destination $dest -Force
                    $copied[$trial.archive] = $true
                    Write-Host "Saved $($trial.archive) ($($trial.resource), $($trial.condition), $($trial.status))"
                }
            }
            if ($ready) {
                Move-Item -LiteralPath $incoming -Destination $manifestFile -Force
                if ($manifest.state -ne 'running') { break }
            }
        }
        if ($timer.Elapsed.TotalSeconds -gt $runBudget + 300 -or (!(Test-Path -LiteralPath $manifestFile) -and $timer.Elapsed.TotalMinutes -gt 8)) {
            throw 'Timed out waiting for guest data. Inspect the Ubuntu console and aios-collector.service.'
        }
        Start-Sleep -Seconds 8
    }
    Invoke-Tool $vmrun ($hostArgs + @('stop',$vmx,'soft')) -Timeout 90 -AllowFailure | Out-Null
    if (!$LocalOnly -and $manifest.trials.Count) {
        try { Publish-Run $data }
        catch {
            if (!$TemplateDirectory) { throw }
            Write-Warning "Local data saved in $data. GitHub upload failed. Use -PublishRun to retry. $_"
        }
    }
    if ($manifest.state -ne 'complete') { throw "Collection ended with state $($manifest.state). Inspect $manifestFile." }
    Write-Host "Collection complete. Data saved in $data"
} catch {
    Write-Warning "Campaign files are in $run. Completed downloads are in $data."
    throw
} finally {
    if (!$PrepareTemplate -and (Test-Path -LiteralPath (Join-Path $data 'manifest.json') -PathType Leaf)) {
        try { & (Join-Path $PSScriptRoot 'Export-AIOS-Training.ps1') -DataDirectory $data }
        catch { Write-Warning "Training export failed. The raw collection is in $data. $_" }
    }
    if ($TemplateDirectory -and (Test-Path -LiteralPath $vmx)) {
        $running = Invoke-Tool $vmrun ($hostArgs + @('list')) -AllowFailure
        if ($running.Code -eq 0 -and ($running.Out -split '\r?\n') -notcontains $vmx) {
            $configuration = Get-Content -LiteralPath $vmx -Raw
            Write-LF $vmx ($configuration -replace '(?mi)^guestinfo\.aios_run\s*=.*\r?\n?', '')
        }
    }
    # The ISO is only for first boot. Keep the stock ISO untouched.
    if (Test-Path -LiteralPath $yaml) { Remove-Item -LiteralPath $yaml -Force }
    if ((Test-Path -LiteralPath $vmx) -and (Get-Content -LiteralPath $vmx -Raw) -match '(?m)^sata0:1\.present\s*=\s*"FALSE"') {
        if (Test-Path -LiteralPath $modified) { Remove-Item -LiteralPath $modified -Force }
    }
}
