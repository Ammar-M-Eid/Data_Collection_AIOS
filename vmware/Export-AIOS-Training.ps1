#Requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DataDirectory,
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$data = (Resolve-Path -LiteralPath $DataDirectory).Path
if (!$OutputDirectory) { $OutputDirectory = Join-Path $data 'training' }
$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
if (Test-Path -LiteralPath $output) { throw "Training export already exists: $output" }
$manifest = Get-Content -LiteralPath (Join-Path $data 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
if ($manifest.schema -ne 1 -or $manifest.run_id -cnotmatch '^\d{8}t\d{6}z-[a-f0-9]{12}$') {
    throw 'Unsupported campaign manifest.'
}

function Read-ArchiveEntry($Entry) {
    if (!$Entry) { throw 'Required archive entry is missing.' }
    $reader = [IO.StreamReader]::new($Entry.Open())
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Get-Time($Event) {
    if ($null -ne $Event) { return [long]$Event.monotonic_timestamp_ns }
    return 0L
}

function Get-Number($Value) {
    $parsed = 0.0
    if ($null -ne $Value -and [double]::TryParse($Value, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and [double]::IsFinite($parsed)) {
        return $parsed
    }
}

function Get-Rate($Current, $Previous, $Seconds, $Scale = 1) {
    if ($null -ne $Current -and $null -ne $Previous -and $Current -ge $Previous) {
        return [math]::Round(($Current - $Previous) * $Scale / $Seconds, 6)
    }
}

function Get-DiskCounters($Row, [string[]]$Disks) {
    if (!$Disks.Count -or !$Row.diskstats_json) { return }
    $table = ConvertFrom-Json -InputObject $Row.diskstats_json -AsHashtable
    $total = [double[]]::new(5)
    foreach ($name in $Disks) {
        $d = $table[$name]
        if ($d.Count -lt 10) { return }
        # Linux diskstats fields following the device name. Sectors here are 512 bytes.
        $fields = @(0, 4, 2, 6, 9)
        for ($i = 0; $i -lt $fields.Count; $i++) { $total[$i] += [double]$d[$fields[$i]] }
    }
    return ,$total
}

function Add-TableRows($Rows, $Columns, [string]$Path) {
    $Rows | Select-Object $Columns | Export-Csv -LiteralPath $Path -Append -Encoding utf8NoBOM
}

$resources = 'cpu', 'memory', 'io'
$gauges = [ordered]@{
    cpu_busy_pct = 'cpu_busy_pct'; runnable_processes = 'procs_running'; blocked_processes = 'procs_blocked'
    load_1m = 'load_1m'; memory_available_kib = 'meminfo_MemAvailable'; memory_cached_kib = 'meminfo_Cached'
    swap_free_kib = 'meminfo_SwapFree'; dirty_kib = 'meminfo_Dirty'; writeback_kib = 'meminfo_Writeback'
}
$rates = [ordered]@{
    context_switches_per_s = 'ctxt'; forks_per_s = 'processes'; major_faults_per_s = 'vmstat_pgmajfault'
    swap_in_pages_per_s = 'vmstat_pswpin'; swap_out_pages_per_s = 'vmstat_pswpout'
}
$diskFields = 'disk_reads_per_s', 'disk_writes_per_s', 'disk_read_bytes_per_s', 'disk_write_bytes_per_s', 'disk_busy_ms_per_s'
$diskScales = 1, 1, 512, 512, 1
$psiFields = foreach ($resource in $resources) { "${resource}_psi_some_pct"; "${resource}_psi_full_pct" }
$forecastFields = foreach ($resource in $resources) { "${resource}_psi_some_next_5s_pct" }
$keys = 'run_id', 'trial_id', 'sample_index'
$featureColumns = $keys + @($gauges.Keys) + @($rates.Keys) + $diskFields + $psiFields
$targetColumns = $keys + @('monotonic_timestamp_ns', 'phase', 'lock_state', 'psi_horizon_seconds') + $forecastFields
$trialColumns = @('run_id','machine_id','trial_id','archive','intended_load','intended_condition','collection_status',
    'pressure_signal','export_status','telemetry_rows','training_rows','normal_rows','stall_rows','deadlock_rows','detail')
$index = [Collections.Generic.List[object]]::new()
$counts = @{ normal = 0; stall = 0; deadlock = 0 }
$stage = New-Item -ItemType Directory -Path (Join-Path (Split-Path -Parent $output) ('.aios-training-' + [guid]::NewGuid().ToString('N')))
$featureFile = Join-Path $stage.FullName 'features.csv'
$targetFile = Join-Path $stage.FullName 'targets.csv'
$trialFile = Join-Path $stage.FullName 'trials.csv'
($featureColumns -join ',') | Set-Content -LiteralPath $featureFile -Encoding utf8NoBOM
($targetColumns -join ',') | Set-Content -LiteralPath $targetFile -Encoding utf8NoBOM
($trialColumns -join ',') | Set-Content -LiteralPath $trialFile -Encoding utf8NoBOM
$disks = @($manifest.hardware_observed.block_devices | Where-Object type -eq 'disk' | ForEach-Object name)
$seen = @{}

foreach ($entry in $manifest.trials) {
    if ($entry.archive -cnotmatch '^trial-\d{3,}\.zip$' -or $seen.ContainsKey($entry.archive)) {
        throw 'Invalid or duplicate trial archive in manifest.'
    }
    $seen[$entry.archive] = $true
    $trialId = [IO.Path]::GetFileNameWithoutExtension($entry.archive)
    $info = [ordered]@{
        run_id = $manifest.run_id; machine_id = $manifest.machine_id; trial_id = $trialId; archive = $entry.archive
        intended_load = $entry.resource; intended_condition = $entry.condition; collection_status = $entry.status
        pressure_signal = ''; export_status = 'excluded'; telemetry_rows = 0; training_rows = 0
        normal_rows = 0; stall_rows = 0; deadlock_rows = 0; detail = ''
    }
    try {
        $archivePath = Join-Path $data $entry.archive
        if ((Get-FileHash -LiteralPath $archivePath).Hash -ine $entry.sha256) { throw 'Archive SHA-256 mismatch.' }
        $zip = [IO.Compression.ZipFile]::OpenRead($archivePath)
        try {
            $labels = Read-ArchiveEntry ($zip.GetEntry('labels.json')) | ConvertFrom-Json -AsHashtable
            if ($labels.resource -cne $entry.resource -or $labels.condition -cne $entry.condition -or
                $labels.status -cne $entry.status) { throw 'Manifest and trial labels disagree.' }
            $info.pressure_signal = $labels.pressure_signal
            $csv = @($zip.Entries | Where-Object FullName -cmatch '^telemetry/system_[^/]+\.csv$')
            if ($csv.Count -ne 1) { throw 'Expected one system telemetry CSV.' }
            $rows = @(Read-ArchiveEntry $csv[0] | ConvertFrom-Csv)
            $info.telemetry_rows = $rows.Count
        } finally { $zip.Dispose() }
        if ($entry.status -cne 'complete') { throw "Collection incomplete: $($labels.error)" }
        $e = $labels.events
        $baseline = Get-Time $e.baseline_start
        $load = Get-Time $e.load_start
        $observed = Get-Time $e.probe_observed
        $recovery = Get-Time $e.recovery_start
        $end = Get-Time $e.recovery_end
        if (!($baseline -gt 0 -and $baseline -lt $load -and $load -lt $observed -and
                $observed -lt $recovery -and $recovery -lt $end) -or
            $e.probe_observed.condition -cne $entry.condition) { throw 'Missing or inconsistent phase evidence.' }
        $activeStart = $activeEnd = 0L
        $p = $e.probe_observed
        $edges = @($p.wait_edges)
        $waits = @($p.failed_nonblocking_acquires | ForEach-Object { Get-Time $_ })
        switch -CaseSensitive ($entry.condition) {
            'control' {
                $finished = Get-Time $e.probe_completed
                if ($edges.Count -or $finished -lt $observed -or $finished -gt $recovery) { throw 'Invalid control evidence.' }
                # The control workers exit quickly. Keep the rest of the matched, healthy load window.
                $probeEnd = $recovery
            }
            'stall' {
                if ($edges.Count -ne 1 -or $edges[0][0] -ne $p.tids[0] -or $edges[0][1] -ne $p.tids[1] -or
                    $waits.Count -ne 2 -or $waits[0] -le 0 -or $waits[1] -ne 0) { throw 'Missing one-way lock wait evidence.' }
                $activeStart = $waits[0]
                $activeEnd = Get-Time $e.probe_completed.finished[0]
                $probeEnd = $activeEnd
            }
            'deadlock' {
                if ($edges.Count -ne 2 -or $edges[0][0] -ne $p.tids[0] -or $edges[0][1] -ne $p.tids[1] -or
                    $edges[1][0] -ne $p.tids[1] -or $edges[1][1] -ne $p.tids[0] -or
                    $waits.Count -ne 2 -or $waits[0] -le 0 -or $waits[1] -le 0 -or
                    (Get-Time $e.probe_terminated) -lt (Get-Time $e.deadlock_termination_requested)) {
                    throw 'Missing confirmed two-way lock cycle or termination.'
                }
                $activeStart = [math]::Max($waits[0], $waits[1])
                $activeEnd = Get-Time $e.deadlock_termination_requested
                $probeEnd = Get-Time $e.probe_terminated
            }
            default { throw 'Unknown lock condition.' }
        }
        if ($probeEnd -lt $observed -or $probeEnd -gt $recovery -or
            ($activeStart -and !($load -lt $activeStart -and $activeStart -le $observed -and
                $observed -lt $activeEnd -and $activeEnd -le $probeEnd))) { throw 'Invalid lock evidence timing.' }

        $times = @($rows | ForEach-Object { [long]$_.monotonic_timestamp_ns })
        if ($times.Count -lt 2 -or $times[0] -le 0) { throw 'Insufficient system telemetry.' }
        $segments = [int[]]::new($times.Count)
        for ($i = 1; $i -lt $times.Count; $i++) {
            $delta = $times[$i] - $times[$i - 1]
            if ($delta -le 0) { throw 'Sample timestamps are not strictly increasing.' }
            $segments[$i] = $segments[$i - 1] + [int]($delta -gt 1500000000)
        }
        $trialFeatures = [Collections.Generic.List[object]]::new()
        $trialTargets = [Collections.Generic.List[object]]::new()
        $future = 1
        $previousDisk = Get-DiskCounters $rows[0] $disks
        for ($i = 1; $i -lt $rows.Count; $i++) {
            $row = $rows[$i]
            $prev = $rows[$i - 1]
            $t = $times[$i]
            $before = $times[$i - 1]
            $disk = Get-DiskCounters $row $disks
            $lastDisk = $previousDisk
            $previousDisk = $disk
            if ($before -lt $baseline -or $t -ge $end -or $segments[$i] -ne $segments[$i - 1]) { continue }
            $probeStart = if ($activeStart) { $activeStart } else { $observed }
            if (@($load, $probeStart, $activeEnd, $probeEnd, $recovery).Where({ $before -lt $_ -and $_ -le $t }).Count -or
                ($t -ge $probeEnd -and $t -lt $recovery) -or
                ($entry.condition -ceq 'deadlock' -and $t -ge $activeEnd -and $t -lt $probeEnd)) { continue }
            $phase = if ($t -lt $load) { 'baseline' } elseif ($t -lt $probeStart) { 'load_lead' } elseif ($t -lt $recovery) { 'observation' } else { 'recovery' }
            $state = if ($activeStart -and $t -ge $activeStart -and $t -lt $activeEnd) { $entry.condition } else { 'normal' }
            $seconds = ($t - $before) / 1e9
            $f = [ordered]@{ run_id = $manifest.run_id; trial_id = $trialId; sample_index = $i }
            $y = [ordered]@{ run_id = $manifest.run_id; trial_id = $trialId; sample_index = $i
                monotonic_timestamp_ns = $t; phase = $phase; lock_state = $state; psi_horizon_seconds = $null }
            foreach ($key in $gauges.Keys) { $f[$key] = Get-Number $row.($gauges[$key]) }
            foreach ($key in $rates.Keys) {
                $name = $rates[$key]
                $f[$key] = Get-Rate (Get-Number $row.$name) (Get-Number $prev.$name) $seconds
            }
            for ($j = 0; $j -lt $diskFields.Count; $j++) {
                if ($null -ne $disk -and $null -ne $lastDisk) {
                    $f[$diskFields[$j]] = Get-Rate $disk[$j] $lastDisk[$j] $seconds $diskScales[$j]
                }
            }
            foreach ($key in $psiFields) {
                $name = $key.Replace('_pct', '_total_us')
                $value = Get-Rate (Get-Number $row.$name) (Get-Number $prev.$name) $seconds 0.0001
                if ($null -ne $value) { $f[$key] = [math]::Min(100, $value) }
            }
            while ($future -lt $times.Count -and $times[$future] -lt ($t + 5e9)) { $future++ }
            if ($future -lt $times.Count -and $times[$future] -lt $end -and $segments[$future] -eq $segments[$i] -and
                ($times[$future] - $t) -le 6.5e9) {
                $horizon = ($times[$future] - $t) / 1e9
                $y.psi_horizon_seconds = [math]::Round($horizon, 6)
                foreach ($resource in $resources) {
                    $name = "${resource}_psi_some_total_us"
                    $prior = Get-Number $row.$name
                    $valid = $null -ne $prior
                    for ($j = $i + 1; $valid -and $j -le $future; $j++) {
                        $next = Get-Number $rows[$j].$name
                        $valid = $null -ne $next -and $next -ge $prior
                        $prior = $next
                    }
                    if ($valid) {
                        $futureRate = Get-Rate $prior (Get-Number $row.$name) $horizon 0.0001
                        $y["${resource}_psi_some_next_5s_pct"] = [math]::Min(100, $futureRate)
                    }
                }
            }
            $trialFeatures.Add([pscustomobject]$f)
            $trialTargets.Add([pscustomobject]$y)
        }
        if (!$trialFeatures.Count) { throw 'No samples remain after timing checks.' }
        if ($entry.condition -cne 'control' -and !($trialTargets.lock_state -ccontains $entry.condition)) {
            throw 'No usable samples cover the confirmed lock event.'
        }
        $info.training_rows = $trialFeatures.Count
        foreach ($state in @('normal','stall','deadlock')) {
            $info["${state}_rows"] = @($trialTargets | Where-Object lock_state -CEQ $state).Count
        }
        $info.export_status = 'included'
    } catch {
        $info.detail = $_.Exception.Message
    }
    if ($info.export_status -ceq 'included') {
        Add-TableRows $trialFeatures $featureColumns $featureFile
        Add-TableRows $trialTargets $targetColumns $targetFile
        foreach ($state in @('normal','stall','deadlock')) { $counts[$state] += $info["${state}_rows"] }
    }
    $index.Add([pscustomobject]$info)
}

$missing = @('normal','stall','deadlock').Where({ !$counts[$_] })
$total = $counts.normal + $counts.stall + $counts.deadlock
if ($index.Count) { Add-TableRows $index $trialColumns $trialFile }
[ordered]@{
    schema = 1; run_id = $manifest.run_id; machine_id = $manifest.machine_id; source_revision = $manifest.source_revision
    campaign_state = $manifest.state; raw_data_manifest = 'manifest.json'
    configured_hardware = $manifest.hardware; observed_hardware = $manifest.hardware_observed
    sample_key = $keys; model_input_columns = @($featureColumns | Where-Object { $_ -notin $keys })
    lock_detection_target = 'lock_state'; psi_forecast_targets = $forecastFields
    included_trials = @($index | Where-Object export_status -eq 'included').Count
    excluded_trials = @($index | Where-Object export_status -eq 'excluded').Count
    training_rows = $total; lock_class_rows = $counts; absent_lock_classes = @($missing)
    split_group = 'machine_id'; fallback_split_group = 'run_id'
    missing_value = 'empty cell'; gap_limit_seconds = 1.5; psi_target_horizon_seconds = @(5, 6.5)
} | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $stage.FullName 'dataset.json') -Encoding utf8NoBOM
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'TRAINING.md') -Destination (Join-Path $stage.FullName 'README.md')
Move-Item -LiteralPath $stage.FullName -Destination $output
Write-Host "Training export: $output ($total rows; $($missing.Count) absent lock classes)"
