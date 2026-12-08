#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$RunRoot,
    [ValidateRange(1,20)][int]$TrialMinutes,
    [ValidateRange(3,2400)][int]$RunMinutes,
    [string]$ResourceList,
    [ValidateRange(1,10)][int]$Repeats,
    [ValidateRange(1,10)][int]$DeadlockRepeats,
    [ValidateSet('balanced','strong')][string]$PressureProfile,
    [ValidateRange(2,12)][int]$GuestRamGiB,
    [ValidateRange(2,8)][int]$GuestVcpus,
    [ValidateRange(1.5,6)][double]$HostReserveGiB,
    [switch]$LocalOnly,
    [switch]$Configure
)

$ErrorActionPreference = 'Stop'

function Read-WholeNumber([string]$Label, [int]$Default, [int]$Min, [int]$Max) {
    while ($true) {
        $value = Read-Host "$Label [$Default]"
        if ([string]::IsNullOrWhiteSpace($value)) { return $Default }
        $parsed = 0
        if ([int]::TryParse($value, [ref]$parsed) -and $parsed -ge $Min -and $parsed -le $Max) { return $parsed }
        Write-Host "Enter a whole number from $Min through $Max."
    }
}

function Find-Exe($name, $fallback) {
    $app = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($app) { return $app.Source }
    $fallback | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
}

function Find-VMware {
    $locations = @(
        (Join-Path ${env:ProgramFiles(x86)} 'VMware\VMware Workstation'),
        (Join-Path $env:ProgramFiles 'VMware\VMware Workstation')
    )
    foreach ($key in @('HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation', 'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation')) {
        $entry = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        if ($entry.InstallPath) { $locations += $entry.InstallPath }
    }
    $locations | Where-Object {
        (Test-Path -LiteralPath (Join-Path $_ 'vmrun.exe') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $_ 'vmware-vdiskmanager.exe') -PathType Leaf)
    } | Select-Object -First 1
}

function Install-Bundled($name, $expectedPublisher) {
    $file = Join-Path $PSScriptRoot "installers\$name"
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing offline installer: $file" }
    $signer = Get-AuthenticodeSignature -LiteralPath $file
    if ($signer.Status -ne 'Valid' -or $signer.SignerCertificate.Subject -notmatch $expectedPublisher) {
        throw "Could not verify the publisher signature on $file."
    }
    Write-Host "Opening $name. Complete any Windows or installer prompts."
    $setup = if ([IO.Path]::GetExtension($file) -eq '.msi') {
        Start-Process msiexec.exe -ArgumentList "/i `"$file`"" -Wait -PassThru
    } else {
        Start-Process -FilePath $file -Wait -PassThru
    }
    if ($setup.ExitCode -in @(1641,3010)) { throw 'Restart Windows, then double-click Run-AIOS.cmd again.' }
    if ($setup.ExitCode -ne 0) { throw "$name exited with code $($setup.ExitCode)." }
}

$disk = Join-Path $PSScriptRoot 'template\guest.vmdk.gz'
$bundle = Join-Path $PSScriptRoot 'repo.bundle'
foreach ($file in @($disk, $bundle, (Join-Path $PSScriptRoot 'template\template.json'))) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "USB kit is incomplete: $file is missing." }
}
if (!$RunRoot) { $RunRoot = Join-Path $env:LOCALAPPDATA 'AIOS-VMware' }
$RunRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RunRoot)
$spec = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'template\template.json') -Raw | ConvertFrom-Json
if ($spec.schema -ne 1 -or $spec.disk_gib -notin @(32,40,48) -or $spec.source_revision -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
    throw 'The USB template manifest is invalid.'
}
if (!$HostReserveGiB) {
    $HostReserveGiB = if ($spec.default_host_reserve_gib) { $spec.default_host_reserve_gib } else { 3.0 }
}
if ($Configure) {
    if (!$PSBoundParameters.ContainsKey('RunRoot')) {
        $destination = Read-Host "Data destination on this PC [$RunRoot]"
        if (![string]::IsNullOrWhiteSpace($destination)) {
            $RunRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($destination.Trim().Trim('"'))
        }
    }
    if (!$Repeats) { $Repeats = Read-WholeNumber 'Control and stall trials per workload' 1 1 10 }
    if (!$DeadlockRepeats) { $DeadlockRepeats = Read-WholeNumber 'Deadlock trials per workload' 3 1 10 }
    if (!$ResourceList) { $ResourceList = Read-Host 'Comma-separated loads [none,cpu,memory,io]' }
    if (!$ResourceList) { $ResourceList = 'none,cpu,memory,io' }
    $loads = @($ResourceList.Split(',') | ForEach-Object { $_.Trim().ToLowerInvariant() } | Select-Object -Unique)
    if (@($loads | Where-Object { $_ -notin @('none','cpu','memory','io') }).Count) {
        throw 'Choose workload types from none,cpu,memory,io.'
    }
    if (!$PressureProfile) {
        do { $profile = Read-Host 'Pressure profile: B = balanced, S = strong [B]' } until (!$profile -or $profile -match '^[bs]$')
        $PressureProfile = if ($profile -ieq 'S') { 'strong' } else { 'balanced' }
    }
    if (!$TrialMinutes -and !$RunMinutes) {
        $trials = $loads.Count * (2 * $Repeats + $DeadlockRepeats)
        do {
            $mode = Read-Host 'Duration mode: T = total planned minutes, P = minutes per trial [P]'
        } until (!$mode -or $mode -match '^[tp]$')
        if ($mode -ieq 'T') {
            $RunMinutes = Read-WholeNumber 'Total planned workload minutes' ($trials * 2) $trials ($trials * 20)
        } else {
            $TrialMinutes = Read-WholeNumber 'Minutes per trial' 2 1 20
        }
    }
    $minimum = if ($spec.image_kind -ceq 'server') { 2 } else { 4 }
    if (!$GuestRamGiB) { $GuestRamGiB = Read-WholeNumber 'Guest RAM in GiB' $minimum $minimum 12 }
    if (!$GuestVcpus) { $GuestVcpus = Read-WholeNumber 'Number of guest vCPUs' 2 2 8 }
    if (!$LocalOnly) { $LocalOnly = (Read-Host 'Save locally only? [y/N]') -match '^(y|yes)$' }
}
function Test-RunDrive([IO.DriveInfo]$Drive, [long]$RequiredBytes) {
    if (!$Drive.IsReady -or $Drive.DriveType -ne [IO.DriveType]::Fixed -or $Drive.AvailableFreeSpace -lt $RequiredBytes) {
        return $false
    }
    # Some USB SSDs report Fixed. Check their bus type when Windows exposes it.
    try {
        $disk = Get-Partition -DriveLetter $Drive.Name.Substring(0, 1) -ErrorAction Stop | Get-Disk -ErrorAction Stop
    } catch {
        return $true
    }
    return $disk.BusType -notcontains 'USB'
}

$required = ($spec.disk_gib + 8) * 1GB
$target = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($RunRoot))
if (!(Test-RunDrive $target $required)) {
    $RunRoot = Read-Host "Enter a folder on an internal drive with at least $($spec.disk_gib + 8) GiB free"
    if ([string]::IsNullOrWhiteSpace($RunRoot)) { throw 'A local run folder is required.' }
    $RunRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RunRoot.Trim().Trim('"'))
    $target = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($RunRoot))
    if (!(Test-RunDrive $target $required)) {
        throw 'The selected location must be on an internal drive with enough free space.'
    }
}

$gitPaths = @((Join-Path $env:ProgramFiles 'Git\cmd\git.exe'), (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe'))
$pwshPaths = @((Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'))
$git = Find-Exe 'git.exe' $gitPaths
$pwsh = Find-Exe 'pwsh.exe' $pwshPaths
$vmware = Find-VMware
if (!$git) {
    Install-Bundled 'Git.exe' 'Git for Windows|Schindelin'
    $git = Find-Exe 'git.exe' $gitPaths
}
if (!$pwsh -or (& $pwsh -NoProfile -Command '$PSVersionTable.PSVersion -ge [version]::new(7, 2)') -ne 'True') {
    Install-Bundled 'PowerShell.msi' 'Microsoft'
    $pwsh = $pwshPaths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
}
if (!$vmware) {
    Install-Bundled 'VMware.exe' 'VMware|Broadcom'
    $vmware = Find-VMware
}
if (!$git -or !$pwsh -or !$vmware) { throw 'Could not find all required Windows components after setup.' }

$env:PATH = "$(Split-Path -Parent $git);$env:PATH"
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'Never'
$checkout = Join-Path $env:LOCALAPPDATA ('AIOS\usb-' + $spec.source_revision)
if (!(Test-Path -LiteralPath $checkout)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $checkout) -Force | Out-Null
    $bundleBranch = if ($spec.bundle_branch) { $spec.bundle_branch } else { 'main' }
    & $git clone --branch $bundleBranch -- $bundle $checkout
    if ($LASTEXITCODE -ne 0) { throw 'Could not restore the bundled repository.' }
}
$revision = & $git -C $checkout rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $revision -cne $spec.source_revision) { throw 'The local checkout does not match this USB kit.' }
$launcher = Join-Path $checkout 'vmware\Run-AIOS-VM.ps1'
$argsForLauncher = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$launcher,
    '-TemplateDirectory',(Join-Path $PSScriptRoot 'template'),'-RunRoot',$RunRoot,'-VMwareDirectory',$vmware)
if ($LocalOnly) { $argsForLauncher += '-LocalOnly' }
if ($TrialMinutes) { $argsForLauncher += @('-TrialMinutes', $TrialMinutes) }
if ($RunMinutes) { $argsForLauncher += @('-RunMinutes', $RunMinutes) }
if ($ResourceList) { $argsForLauncher += @('-ResourceList', $ResourceList) }
if ($Repeats) { $argsForLauncher += @('-Repeats', $Repeats) }
if ($DeadlockRepeats) { $argsForLauncher += @('-DeadlockRepeats', $DeadlockRepeats) }
if ($PressureProfile) { $argsForLauncher += @('-PressureProfile', $PressureProfile) }
if ($GuestRamGiB) { $argsForLauncher += @('-GuestRamGiB', $GuestRamGiB) }
if ($GuestVcpus) { $argsForLauncher += @('-GuestVcpus', $GuestVcpus) }
$argsForLauncher += @('-HostReserveGiB', $HostReserveGiB.ToString([Globalization.CultureInfo]::InvariantCulture))
& $pwsh @argsForLauncher
exit $LASTEXITCODE
