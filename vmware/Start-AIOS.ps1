#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Local')]
param(
    [string]$IsoPath,
    [string]$RunRoot,
    [string]$WslDistribution,
    [string]$VMwareInstaller,
    [Parameter(Mandatory, ParameterSetName = 'Smoke')][switch]$SmokeTest,
    [Parameter(Mandatory, ParameterSetName = 'Upload')][switch]$Publish,
    [Parameter(Mandatory, ParameterSetName = 'Resume', DontShow)][switch]$Resume
)

$ErrorActionPreference = 'Stop'
$profileRoot = Join-Path $env:LOCALAPPDATA 'AIOS'
$statePath = Join-Path $profileRoot 'setup-resume.json'

function Find-Application([string]$Name, [string[]]$KnownPaths = @()) {
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { return $command.Source }
    $KnownPaths | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
}

function Invoke-Checked([string]$Exe, [string[]]$CommandArguments, [string]$Failure) {
    & $Exe @CommandArguments
    if ($LASTEXITCODE -ne 0) { throw "$Failure (exit code $LASTEXITCODE)." }
}

function Request-Restart {
    New-Item -ItemType Directory -Path $profileRoot -Force | Out-Null
    $resumeScript = Join-Path $profileRoot 'Resume-AIOS.ps1'
    if ($PSCommandPath -ne $resumeScript) { Copy-Item -LiteralPath $PSCommandPath -Destination $resumeScript -Force }
    $command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -Resume' -f $resumeScript
    if ($command.Length -gt 260) {
        throw 'Windows needs a restart. The profile path is too long to register automatic resumption. Restart and rerun the original launcher.'
    }
    @{
        IsoPath = $iso
        RunRoot = $RunRoot
        WslDistribution = $WslDistribution
        VMwareInstaller = $VMwareInstaller
        SmokeTest = [bool]$SmokeTest
        Publish = [bool]$Publish
    } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
    $runOnce = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
    New-Item -Path $runOnce -Force | Out-Null
    New-ItemProperty -LiteralPath $runOnce -Name 'AIOS-VMware-Setup' -PropertyType String -Value $command -Force | Out-Null
    Write-Host 'Restart Windows and sign back into this account. AIOS setup will resume automatically.'
}

function Install-WithWinGet([string]$Package) {
    $winget = Find-Application 'winget.exe'
    if (!$winget) {
        throw 'WinGet is missing. Install or update Microsoft App Installer, then rerun the launcher.'
    }
    Write-Host "Installing $Package from WinGet."
    Invoke-Checked $winget @('install', '--id', $Package, '--exact', '--source', 'winget',
        '--silent', '--accept-source-agreements') "WinGet installation of $Package failed"
}

function Find-VMwareDirectory {
    $locations = @(
        (Join-Path ${env:ProgramFiles(x86)} 'VMware\VMware Workstation'),
        (Join-Path $env:ProgramFiles 'VMware\VMware Workstation')
    )
    foreach ($key in @('HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation', 'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation')) {
        $info = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        if ($info.InstallPath) { $locations += $info.InstallPath }
    }
    $locations | Where-Object {
        (Test-Path -LiteralPath (Join-Path $_ 'vmrun.exe') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $_ 'vmware-vdiskmanager.exe') -PathType Leaf)
    } | Select-Object -First 1
}

function Get-WSLNames([string]$WslExe) {
    $ErrorActionPreference = 'Continue'
    $list = & $WslExe --list --quiet 2>$null
    if ($LASTEXITCODE -ne 0) { return }
    # Older WSL versions write UTF-16 to redirected stdout.
    (($list -join "`n") -replace '[\x00\x0d\uFEFF]', '') -split "`n" |
        ForEach-Object { $_.Trim() } | Where-Object { $_ }
}

if ($Resume) {
    try {
        $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        Remove-Item -LiteralPath $statePath
        $IsoPath = $state.IsoPath
        $RunRoot = $state.RunRoot
        $WslDistribution = $state.WslDistribution
        $VMwareInstaller = $state.VMwareInstaller
        $SmokeTest = $state.SmokeTest
        $Publish = $state.Publish
    } catch {
        Read-Host "AIOS could not reload the setup state. Press Enter to close. $_" | Out-Null
        throw
    }
}

try {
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

    $gitPaths = @((Join-Path $env:ProgramFiles 'Git\cmd\git.exe'), (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe'))
    $git = Find-Application 'git.exe' $gitPaths
    if (!$git) {
        Install-WithWinGet 'Git.Git'
        $git = Find-Application 'git.exe' $gitPaths
        if (!$git) { throw 'Could not find Git after WinGet installation.' }
    }
    $pwshPaths = @((Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'))
    $pwsh = Find-Application 'pwsh.exe' $pwshPaths
    if (!$pwsh -or (& $pwsh -NoProfile -Command '$PSVersionTable.PSVersion -ge [version]::new(7, 2)') -ne 'True') {
        Install-WithWinGet 'Microsoft.PowerShell'
        $pwsh = if (Test-Path -LiteralPath $pwshPaths[0]) { $pwshPaths[0] } else { Find-Application 'pwsh.exe' }
        if (!$pwsh -or (& $pwsh -NoProfile -Command '$PSVersionTable.PSVersion -ge [version]::new(7, 2)') -ne 'True') {
            throw 'Could not find PowerShell 7.2 or newer after WinGet installation.'
        }
    }
    # Existing PowerShell sessions may not have picked up the WinGet Git PATH entry.
    $env:PATH = "$(Split-Path -Parent $git);$env:PATH"

    $vmware = Find-VMwareDirectory
    if (!$vmware) {
        if (!$VMwareInstaller) {
            Write-Host 'VMware Workstation Pro is missing. Broadcom requires sign-in and license review to download it.'
            Start-Process 'https://knowledge.broadcom.com/external/article?legacyId=2057907'
            $VMwareInstaller = Read-Host 'Download the Windows installer, then paste its .exe path here'
        }
        if ([string]::IsNullOrWhiteSpace($VMwareInstaller)) { throw 'A VMware installer path is required.' }
        $installer = (Resolve-Path -LiteralPath $VMwareInstaller.Trim().Trim('"')).Path
        if ([IO.Path]::GetExtension($installer) -ne '.exe') { throw 'Select the VMware Workstation Pro Windows installer EXE.' }
        $signature = Get-AuthenticodeSignature -LiteralPath $installer
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '\b(VMware|Broadcom)\b') {
            throw 'The selected installer does not have a valid VMware or Broadcom signature.'
        }
        Write-Host 'Complete the VMware installer in its window.'
        $setup = Start-Process -FilePath $installer -Wait -PassThru
        if ($setup.ExitCode -in @(1641, 3010)) { Request-Restart; return }
        if ($setup.ExitCode -ne 0) { throw "VMware installer exited with code $($setup.ExitCode)." }
        $vmware = Find-VMwareDirectory
        if (!$vmware) { throw 'VMware setup finished, but its VM control and disk tools were not found.' }
    }

    $wsl = Find-Application 'wsl.exe' @((Join-Path $env:WINDIR 'System32\wsl.exe'))
    if (!$wsl) { throw 'This Windows installation does not expose wsl.exe. Windows 11 or an up-to-date Windows 10 is required.' }

    $names = @(Get-WSLNames $wsl)
    if (!$WslDistribution) {
        $WslDistribution = $names | Where-Object { $_ -match '^Ubuntu($|[- ])' } | Select-Object -First 1
        if (!$WslDistribution) { $WslDistribution = 'Ubuntu' }
    }
    if ($names -notcontains $WslDistribution) {
        if ($WslDistribution -ne 'Ubuntu') { throw "The requested WSL distribution '$WslDistribution' is not installed." }
        Write-Host 'Installing Ubuntu in WSL. If Ubuntu asks to create a Linux user, finish that setup in its console.'
        $engineAlreadyListed = $names.Count -gt 0
        & $wsl --install --distribution Ubuntu --web-download
        $result = $LASTEXITCODE
        $names = @(Get-WSLNames $wsl)
        if ($names -notcontains 'Ubuntu') {
            if ($result -in @(0, 1641, 3010) -and !$Resume) { Request-Restart; return }
            if (!$Resume -and !$engineAlreadyListed) {
                # Enable machine-wide components separately, then install the
                # distribution under the current Windows account.
                $setup = Start-Process -FilePath $wsl -Verb RunAs -ArgumentList '--install --no-distribution --web-download' -Wait -PassThru
                if ($setup.ExitCode -in @(0, 1641, 3010)) { Request-Restart; return }
                throw "Windows could not enable WSL (exit code $($setup.ExitCode))."
            }
            throw "Ubuntu is still unavailable (exit code $result). Check the WSL setup output above."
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
        $checkout = Join-Path $profileRoot 'collector'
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
                        '-IsoPath', $iso, '-RunRoot', $RunRoot, '-WslDistribution', $WslDistribution,
                        '-VMwareDirectory', $vmware)
        if ($SmokeTest) { $launchArgs += '-SmokeTest' }
        elseif (!$Publish) { $launchArgs += '-LocalOnly' }
        Write-Host "Starting VMware. Run files will be saved under $RunRoot."
        Invoke-Checked $pwsh $launchArgs 'AIOS launcher failed. See the output above for the failing step'
    } finally {
        $env:GIT_TERMINAL_PROMPT = $savedTerminalPrompt
        $env:GCM_INTERACTIVE = $savedGcmInteractive
    }
} catch {
    if ($Resume) { Read-Host "AIOS setup stopped. Press Enter to close. $_" | Out-Null }
    throw
}
