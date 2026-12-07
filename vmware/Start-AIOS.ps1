#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Local')]
param(
    [string]$IsoPath,
    [string]$RunRoot,
    [string]$WslDistribution,
    [Parameter(Mandatory, ParameterSetName = 'Smoke')][switch]$SmokeTest,
    [Parameter(Mandatory, ParameterSetName = 'Upload')][switch]$Publish
)

$ErrorActionPreference = 'Stop'

function Find-Application([string]$Name, [string]$SetupHint) {
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (!$command) { throw "$Name is unavailable. $SetupHint" }
    $command.Source
}

function Invoke-Checked([string]$Exe, [string[]]$CommandArguments, [string]$Failure) {
    & $Exe @CommandArguments
    if ($LASTEXITCODE -ne 0) { throw "$Failure (exit code $LASTEXITCODE)." }
}

if (!$IsoPath) { $IsoPath = Read-Host 'Ubuntu Desktop ISO path' }
if ([string]::IsNullOrWhiteSpace($IsoPath)) { throw 'Enter the path to an Ubuntu Desktop ISO.' }
$iso = (Resolve-Path -LiteralPath $IsoPath.Trim().Trim('"')).Path
if ($iso -notmatch '^[a-zA-Z]:\\' -or [IO.Path]::GetExtension($iso) -ne '.iso' -or
    !(Test-Path -LiteralPath $iso -PathType Leaf)) {
    throw 'Select an ISO file on a local Windows drive.'
}
if (!$RunRoot) {
    $defaultRoot = Join-Path ([IO.Path]::GetPathRoot($iso)) 'AIOS-VMware'
    $RunRoot = Read-Host "Output folder [$defaultRoot]"
    if ([string]::IsNullOrWhiteSpace($RunRoot)) { $RunRoot = $defaultRoot }
}
$RunRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RunRoot.Trim().Trim('"'))
if ($RunRoot -notmatch '^[a-zA-Z]:\\') { throw 'Select an output folder on a local Windows drive.' }

$git = Find-Application 'git.exe' 'Install Git for Windows and reopen PowerShell.'
$pwsh = Find-Application 'pwsh.exe' 'Install PowerShell 7 and reopen your terminal.'
$wsl = Find-Application 'wsl.exe' 'Install and initialize Ubuntu in WSL.'

if (!$WslDistribution) {
    # Older WSL versions return UTF-16 when stdout is redirected. PowerShell
    # 5.1 may decode the Ubuntu names as ASCII characters interspersed with NULs.
    $list = & $wsl --list --quiet
    if ($LASTEXITCODE -ne 0) { throw 'WSL could not list distributions. Run wsl --list --verbose to check WSL.' }
    $names = (($list -join "`n") -replace '[\x00\x0d\uFEFF]', '') -split "`n"
    $WslDistribution = $names | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -match '^Ubuntu($|[- ])' } | Select-Object -First 1
    if (!$WslDistribution) {
        throw 'Ubuntu WSL is required. Run wsl --install -d Ubuntu, open Ubuntu once, and then rerun this launcher.'
    }
}

$wslArgs = @('--distribution', $WslDistribution, '--exec')
$linuxIso = & $wsl @wslArgs wslpath -a -u $iso
if ($LASTEXITCODE -ne 0) { throw "WSL could not translate the ISO path in $WslDistribution." }
Invoke-Checked $wsl ($wslArgs + @('test', '-r', $linuxIso)) "WSL could not read the ISO in $WslDistribution. Check the Windows drive is mounted there"

& $wsl @wslArgs bash -c 'command -v xorriso >/dev/null && command -v openssl >/dev/null'
if ($LASTEXITCODE -ne 0) {
    Write-Host "Installing xorriso and openssl in $WslDistribution (WSL)."
    $apt = @('--distribution', $WslDistribution, '--user', 'root', '--exec', 'apt-get')
    Invoke-Checked $wsl ($apt + @('update')) 'Ubuntu WSL package index update failed'
    Invoke-Checked $wsl ($apt + @('install', '-y', 'xorriso', 'openssl')) 'Ubuntu WSL package install failed'
}

# Disable interactive Git login for this launcher and its subprocesses.
$savedTerminalPrompt = $env:GIT_TERMINAL_PROMPT
$savedGcmInteractive = $env:GCM_INTERACTIVE
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'Never'
try {
    $repo = 'https://github.com/Ammar-M-Eid/Data_Collection_AIOS.git'
    $checkout = Join-Path $env:LOCALAPPDATA 'AIOS\collector'
    if (Test-Path -LiteralPath (Join-Path $checkout '.git')) {
        $remote = & $git -C $checkout remote get-url origin
        if ($LASTEXITCODE -ne 0 -or $remote -cne $repo) { throw "Unexpected Git remote at $checkout." }
        Invoke-Checked $git @('-C', $checkout, 'pull', '--ff-only', 'origin', 'main') 'AIOS repository update failed'
    } else {
        New-Item -ItemType Directory -Path (Split-Path -Parent $checkout) -Force | Out-Null
        Invoke-Checked $git @('clone', '--single-branch', '--branch', 'main', '--', $repo, $checkout) 'AIOS repository clone failed'
    }

    $launcher = Join-Path $checkout 'vmware\Run-AIOS-VM.ps1'
    $launchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $launcher,
                    '-IsoPath', $iso, '-RunRoot', $RunRoot, '-WslDistribution', $WslDistribution)
    if ($SmokeTest) { $launchArgs += '-SmokeTest' }
    elseif (!$Publish) { $launchArgs += '-LocalOnly' }
    Write-Host "Starting VMware. Run files will be saved under $RunRoot."
    Invoke-Checked $pwsh $launchArgs 'AIOS launcher failed. See the output above for the failing step'
} finally {
    $env:GIT_TERMINAL_PROMPT = $savedTerminalPrompt
    $env:GCM_INTERACTIVE = $savedGcmInteractive
}
