#Requires -Version 7.2
[CmdletBinding(DefaultParameterSetName = 'USB')]
param(
    [Parameter(Mandatory, ParameterSetName = 'USB')][string]$UsbDrive,
    [Parameter(Mandatory, ParameterSetName = 'Folder')][string]$DestinationDirectory,
    [Parameter(Mandatory)][string]$IsoPath,
    [Parameter(Mandatory)][string]$GitInstaller,
    [Parameter(Mandatory)][string]$PowerShellInstaller,
    [Parameter(Mandatory)][string]$VMwareInstaller,
    [ValidateRange(2,12)][int]$GuestRamGiB,
    [ValidateRange(1.5,6)][double]$HostReserveGiB = 3,
    [ValidateRange(2,8)][int]$GuestVcpus,
    [string]$BuildRoot,
    [string]$WslDistribution,
    [string]$VMwareDirectory = "${env:ProgramFiles(x86)}\VMware\VMware Workstation"
)

$ErrorActionPreference = 'Stop'

function Check-Installer([string]$Path, [string]$Publisher, [string]$Extension) {
    $file = Get-Item -LiteralPath $Path
    if ($file.PSIsContainer -or $file.Extension -ne $Extension) { throw "Wrong installer format: $Path" }
    $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch $Publisher) {
        throw "Invalid publisher signature for $Path."
    }
    $file
}

function Copy-Verified([string]$From, [string]$To) {
    Copy-Item -LiteralPath $From -Destination $To
    if ((Get-FileHash -LiteralPath $From).Hash -cne (Get-FileHash -LiteralPath $To).Hash) {
        throw "Kit copy verification failed for $To."
    }
}

if ($PSCmdlet.ParameterSetName -eq 'USB') {
    if ($UsbDrive -notmatch '^[A-Za-z]:\\?$') { throw 'Supply a USB drive letter, such as D:.' }
    $target = Join-Path ($UsbDrive.TrimEnd('\') + '\') 'AIOS-USB'
} else {
    $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationDirectory)
}
$parent = Split-Path -Parent $target
if (!$parent -or !(Test-Path -LiteralPath $parent -PathType Container)) {
    throw 'The destination parent folder must already exist.'
}
$drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($target))
if (!$drive.IsReady -or $drive.DriveFormat -notin @('NTFS','exFAT')) {
    throw 'Supply an accessible NTFS or exFAT destination. The Ubuntu ISO exceeds the FAT32 file-size limit.'
}
if (Test-Path -LiteralPath $target) { throw "A kit already exists at $target. Choose a new folder." }

$iso = Get-Item -LiteralPath $IsoPath
if ($iso.PSIsContainer -or $iso.Extension -ne '.iso') { throw 'Supply an Ubuntu Desktop ISO.' }
$gitSetup = Check-Installer $GitInstaller 'Git for Windows|Schindelin' '.exe'
$psSetup = Check-Installer $PowerShellInstaller 'Microsoft' '.msi'
$vmSetup = Check-Installer $VMwareInstaller 'VMware|Broadcom' '.exe'
$baseBytes = $iso.Length + $gitSetup.Length + $psSetup.Length + $vmSetup.Length
Write-Host ('Destination has {0:N1} GiB free. ISO and installers use {1:N1} GiB. The builder checks the exact VM size after preparation.' -f ($drive.AvailableFreeSpace / 1GB), ($baseBytes / 1GB))
if ($drive.AvailableFreeSpace -lt $baseBytes) {
    throw 'Not enough destination space for the ISO and installers.'
}

$repo = Split-Path -Parent $PSScriptRoot
$branch = & git -C $repo branch --show-current
if ($LASTEXITCODE -ne 0 -or !$branch) { throw 'Run the kit builder from a named branch checkout.' }
$changes = & git -C $repo status --porcelain --untracked-files=no
if ($LASTEXITCODE -ne 0 -or $changes) { throw 'Use a clean tracked checkout so the template matches the repository copy.' }

if (!$BuildRoot) { $BuildRoot = Join-Path ([IO.Path]::GetPathRoot($iso.FullName)) 'AIOS-USB-Build' }
$BuildRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BuildRoot)
if ($PSCmdlet.ParameterSetName -eq 'USB' -and [IO.Path]::GetPathRoot($BuildRoot) -ieq $drive.RootDirectory.FullName) {
    throw 'Use a local PC drive for the VM build and smoke test.'
}
$build = Join-Path $BuildRoot ([guid]::NewGuid().ToString('N'))
$builds = Join-Path $build 'build'
$checks = Join-Path $build 'validation'
$runner = Join-Path $PSScriptRoot 'Run-AIOS-VM.ps1'
$buildOptions = @{ IsoPath = $iso.FullName; RunRoot = $builds; VMwareDirectory = $VMwareDirectory }
$buildOptions.HostReserveGiB = $HostReserveGiB
$validationOptions = @{ HostReserveGiB = $HostReserveGiB }
if ($GuestRamGiB) { $buildOptions.GuestRamGiB = $GuestRamGiB; $validationOptions.GuestRamGiB = $GuestRamGiB }
if ($GuestVcpus) { $buildOptions.GuestVcpus = $GuestVcpus; $validationOptions.GuestVcpus = $GuestVcpus }
if ($WslDistribution) { $buildOptions.WslDistribution = $WslDistribution }

& $runner @buildOptions -PrepareTemplate -LocalOnly -ShowVM
$template = Get-ChildItem -LiteralPath $builds -Directory |
    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'template.json') -PathType Leaf }
if (@($template).Count -ne 1) { throw "Could not find the prepared template under $builds." }
$disk = Join-Path $template.FullName 'guest.vmdk'
$packageTemplate = Join-Path $build 'template'
New-Item -ItemType Directory -Path $packageTemplate | Out-Null
$compressedDisk = Join-Path $packageTemplate 'guest.vmdk.gz'
Write-Host 'Compressing the prepared template disk on this PC.'
$source = [IO.File]::OpenRead($disk)
try {
    $destination = [IO.File]::Open($compressedDisk, [IO.FileMode]::CreateNew)
    try {
        $gzip = [IO.Compression.GZipStream]::new($destination, [IO.Compression.CompressionLevel]::SmallestSize, $true)
        try { $source.CopyTo($gzip, 1MB) } finally { $gzip.Dispose() }
    } finally { $destination.Dispose() }
} finally { $source.Dispose() }
$metadata = Get-Content -LiteralPath (Join-Path $template.FullName 'template.json') -Raw | ConvertFrom-Json -AsHashtable
$metadata.archive_sha256 = (Get-FileHash -LiteralPath $compressedDisk).Hash
$metadata.bundle_branch = $branch
$metadataPath = Join-Path $packageTemplate 'template.json'
$metadata | ConvertTo-Json | Set-Content -LiteralPath $metadataPath -Encoding utf8NoBOM
$repoBundle = Join-Path $build 'repo.bundle'
& git -C $repo bundle create $repoBundle $branch
if ($LASTEXITCODE -ne 0) { throw 'Could not create the offline Git bundle.' }
$actualBytes = $iso.Length + (Get-Item -LiteralPath $compressedDisk).Length + $gitSetup.Length + $psSetup.Length + $vmSetup.Length + (Get-Item -LiteralPath $repoBundle).Length + 1MB
Write-Host ('Exact kit requirement with reserve: {0:N2} GiB. Destination free space: {1:N2} GiB.' -f ($actualBytes / 1GB), ($drive.AvailableFreeSpace / 1GB))
if ($drive.AvailableFreeSpace -lt $actualBytes) { throw 'The compressed kit does not fit. The destination has not been changed.' }
& $runner @validationOptions -TemplateDirectory $packageTemplate -RunRoot $checks -VMwareDirectory $VMwareDirectory -SmokeTest

$staging = Join-Path $parent ('AIOS-USB-copying-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path @($staging,(Join-Path $staging 'installers'),(Join-Path $staging 'template')) | Out-Null
Copy-Verified $iso.FullName (Join-Path $staging $iso.Name)
Copy-Verified $compressedDisk (Join-Path $staging 'template\guest.vmdk.gz')
Copy-Verified $metadataPath (Join-Path $staging 'template\template.json')
Copy-Verified $repoBundle (Join-Path $staging 'repo.bundle')
Copy-Verified $gitSetup.FullName (Join-Path $staging 'installers\Git.exe')
Copy-Verified $psSetup.FullName (Join-Path $staging 'installers\PowerShell.msi')
Copy-Verified $vmSetup.FullName (Join-Path $staging 'installers\VMware.exe')
foreach ($name in @('Run-AIOS.cmd','Run-USB.ps1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $staging
}
Rename-Item -LiteralPath $staging -NewName (Split-Path -Leaf $target)
Write-Host "Verified kit: $target"
Write-Host 'Double-click Run-AIOS.cmd on each target Windows PC.'
