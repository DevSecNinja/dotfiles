function Get-PackageCacheStateEntry {
    param([hashtable]$State, [string]$Key)
    if ($State.Caches.ContainsKey($Key)) { return $State.Caches[$Key] }
    return $null
}

function Get-PackageCacheFileEntry {
    param([object]$Files, [string]$Path)
    if (-not $Files) { return $null }
    if ($Files -is [System.Collections.IDictionary]) {
        if ($Files.Contains($Path)) { return $Files[$Path] }
        return $null
    }
    $property = $Files.PSObject.Properties[$Path]
    if ($property) { return $property.Value }
    return $null
}

function Merge-PackageCacheFileSnapshot {
    param([object]$Baseline, [object]$Observed)
    $files = @{}
    foreach ($source in @($Baseline, $Observed)) {
        if ($source -is [Collections.IDictionary]) {
            foreach ($key in $source.Keys) { $files[$key] = $source[$key] }
        }
        elseif ($source) {
            foreach ($property in $source.PSObject.Properties) { $files[$property.Name] = $property.Value }
        }
    }
    $files
}

function Get-PackageCacheManagerName {
    @('NuGet', 'uv', 'npm', 'pip')
}

function ConvertTo-PackageCacheFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try { [IO.Path]::GetFullPath($Path.Trim().Trim('"')).TrimEnd('\', '/') }
    catch { $Path.Trim().Trim('"').TrimEnd('\', '/') }
}

function Test-PackageCachePathEqual {
    param([string]$Left, [string]$Right)
    $leftPath = ConvertTo-PackageCacheFullPath $Left
    $rightPath = ConvertTo-PackageCacheFullPath $Right
    return $leftPath -and $rightPath -and
        [string]::Equals($leftPath, $rightPath, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-PackageCacheUtcDateTime {
    param([object]$Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    [datetime]::Parse(
        [string]$Value,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind
    ).ToUniversalTime()
}

function Get-PackageCacheStatePath {
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { return $null }
    Join-Path (Join-Path $env:LOCALAPPDATA 'dotfiles') 'package-cache-health.json'
}

function Read-PackageCacheState {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @{ Version = 1; LastQuickCheckUtc = $null; Caches = @{} }
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($raw.Version -ne 1 -or $null -eq $raw.Caches) { throw 'Unsupported state file format.' }
        $caches = @{}
        foreach ($property in $raw.Caches.PSObject.Properties) {
            $caches[$property.Name] = $property.Value
        }
        return @{ Version = 1; LastQuickCheckUtc = $raw.LastQuickCheckUtc; Caches = $caches }
    }
    catch {
        Write-Warning "Package-cache health state could not be read; this run will establish a new baseline. $($_.Exception.Message)"
        return @{ Version = 1; LastQuickCheckUtc = $null; Caches = @{}; StateReadFailed = $true }
    }
}

function Write-PackageCacheState {
    param([string]$Path, [hashtable]$State, [IO.FileStream]$StateLock)
    if (-not $Path) { throw 'LOCALAPPDATA is not set; the package-cache health baseline cannot be stored.' }
    $directory = Split-Path -Path $Path -Parent
    [void][IO.Directory]::CreateDirectory($directory)
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $lock = $StateLock
    $ownsLock = $null -eq $StateLock
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        while (-not $lock) {
            try {
                $lock = [IO.File]::Open("$Path.lock", [IO.FileMode]::OpenOrCreate,
                    [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            }
            catch [IO.IOException] {
                if ($timer.ElapsedMilliseconds -ge 5000) {
                    throw "Could not lock package-cache state '$Path' within five seconds: $($_.Exception.Message)"
                }
                Start-Sleep -Milliseconds 50
            }
        }
        $current = Read-PackageCacheState -Path $Path
        $newestQuickCheck = $null
        foreach ($timestamp in @($State.LastQuickCheckUtc, $current.LastQuickCheckUtc)) {
            if (-not $timestamp) { continue }
            try { $parsed = ConvertTo-PackageCacheUtcDateTime $timestamp }
            catch {
                Write-Warning "Package-cache health throttle timestamp is invalid. $($_.Exception.Message)"
                continue
            }
            if ($null -eq $newestQuickCheck -or $parsed -gt $newestQuickCheck) { $newestQuickCheck = $parsed }
        }
        if ($newestQuickCheck) { $State.LastQuickCheckUtc = $newestQuickCheck.ToString('o') }
        $State | ConvertTo-Json -Depth 12 |
            Set-Content -LiteralPath $temporaryPath -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $temporaryPath -Destination $Path -Force -ErrorAction Stop
    }
    finally {
        if ($ownsLock -and $lock) { $lock.Dispose() }
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-PackageCacheSnapshot {
    param(
        [string]$Path,
        [Diagnostics.Stopwatch]$Stopwatch,
        [int]$BudgetMilliseconds,
        [int]$EntryLimit
    )

    $files = @{}
    $errors = [Collections.Generic.List[string]]::new()
    try {
        Assert-PackageCacheNoReparsePoint -Path $Path -Purpose 'inspect cache'
    }
    catch {
        return [pscustomobject]@{
            Exists = [IO.Directory]::Exists($Path)
            Complete = $false
            PathUnsafe = $true
            Files = $files
            Errors = @($_.Exception.Message)
            EntryCount = 0
        }
    }
    try {
        $rootAttributes = [IO.File]::GetAttributes($Path)
    }
    catch [IO.DirectoryNotFoundException] {
        return [pscustomobject]@{ Exists = $false; Complete = $true; PathUnsafe = $false; Files = $files; Errors = @(); EntryCount = 0 }
    }
    catch [IO.FileNotFoundException] {
        return [pscustomobject]@{ Exists = $false; Complete = $true; PathUnsafe = $false; Files = $files; Errors = @(); EntryCount = 0 }
    }
    catch {
        return [pscustomobject]@{
            Exists = $false
            Complete = $false
            PathUnsafe = $true
            Files = $files
            Errors = @("Could not inspect cache root '$Path': $($_.Exception.Message)")
            EntryCount = 0
        }
    }
    if ($rootAttributes -band [IO.FileAttributes]::ReparsePoint) {
        return [pscustomobject]@{
            Exists = $true
            Complete = $false
            PathUnsafe = $true
            Files = $files
            Errors = @("Cache root is a reparse point: $Path")
            EntryCount = 0
        }
    }
    if (-not ($rootAttributes -band [IO.FileAttributes]::Directory)) {
        return [pscustomobject]@{
            Exists = $true
            Complete = $false
            PathUnsafe = $true
            Files = $files
            Errors = @("Cache root is not a directory: $Path")
            EntryCount = 0
        }
    }

    $entries = 0
    $complete = $true
    $pathUnsafe = $false
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Path)
    while ($pending.Count -gt 0) {
        if ($Stopwatch.ElapsedMilliseconds -ge $BudgetMilliseconds -or $entries -ge $EntryLimit) {
            $complete = $false
            break
        }
        $directory = $pending.Pop()
        try {
            foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
                if ($Stopwatch.ElapsedMilliseconds -ge $BudgetMilliseconds -or $entries -ge $EntryLimit) {
                    $complete = $false
                    break
                }
                $entries++
                try {
                    $attributes = [IO.File]::GetAttributes($child)
                    if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                        $complete = $false
                        $pathUnsafe = $true
                        $errors.Add("Skipped reparse point: $child")
                        continue
                    }
                    if ($attributes -band [IO.FileAttributes]::Directory) {
                        $pending.Push($child)
                        continue
                    }
                    $info = [IO.FileInfo]::new($child)
                    $files[(ConvertTo-PackageCacheFullPath $child)] = [pscustomobject]@{
                        Length = $info.Length
                        LastWriteUtc = $info.LastWriteTimeUtc.ToString('o')
                    }
                }
                catch {
                    $complete = $false
                    $errors.Add("$child`: $($_.Exception.Message)")
                }
            }
        }
        catch {
            $complete = $false
            $errors.Add("$directory`: $($_.Exception.Message)")
        }
        if (-not $complete) { break }
    }

    [pscustomobject]@{
        Exists = $true
        Complete = $complete
        PathUnsafe = $pathUnsafe
        Files = $files
        Errors = @($errors | Select-Object -First 5)
        EntryCount = $entries
    }
}

function Get-PackageCacheSnapshotChange {
    param(
        [object]$Before,
        [hashtable]$After,
        [switch]$IgnoreNewFiles,
        [datetime]$ObservedAtUtc = [datetime]::UtcNow
    )
    $changed = [Collections.Generic.List[string]]::new()
    foreach ($file in $After.GetEnumerator()) {
        $previous = Get-PackageCacheFileEntry -Files $Before -Path $file.Key
        if (-not $previous) {
            if ($IgnoreNewFiles) { continue }
        }
        elseif ($previous.Length -eq $file.Value.Length -and
            (ConvertTo-PackageCacheUtcDateTime $previous.LastWriteUtc) -eq
            (ConvertTo-PackageCacheUtcDateTime $file.Value.LastWriteUtc)) { continue }

        $changed.Add($file.Key)
    }
    [pscustomobject]@{
        Count = $changed.Count
        Paths = @($changed | Select-Object -First 5)
        AllPaths = @($changed)
        ObservedAtUtc = if ($changed.Count -gt 0) { $ObservedAtUtc.ToUniversalTime().ToString('o') } else { $null }
    }
}

function Get-PackageCacheSnapshotAfterProbe {
    param(
        [string]$Path,
        [object]$BeforeSnapshot,
        [Diagnostics.Stopwatch]$Stopwatch,
        [int]$BudgetMilliseconds,
        [int]$EntryLimit,
        [datetime]$ObservedAtUtc = [datetime]::UtcNow
    )
    $snapshot = Get-PackageCacheSnapshot -Path $Path -Stopwatch $Stopwatch `
        -BudgetMilliseconds $BudgetMilliseconds -EntryLimit $EntryLimit
    $comparable = $BeforeSnapshot.Complete -and $snapshot.Complete
    $changes = if ($comparable) {
        Get-PackageCacheSnapshotChange -Before $BeforeSnapshot.Files -After $snapshot.Files `
            -ObservedAtUtc $ObservedAtUtc
    }
    else { [pscustomobject]@{ Count = $null; Paths = @(); AllPaths = @(); ObservedAtUtc = $null } }
    [pscustomobject]@{
        Complete = $snapshot.Complete
        PathUnsafe = [bool]$snapshot.PathUnsafe
        Errors = $snapshot.Errors
        Comparable = [bool]$comparable
        ChangedCount = $changes.Count
        ChangedPaths = $changes.Paths
        AllChangedPaths = $changes.AllPaths
        ChangedAtUtc = $changes.ObservedAtUtc
        BeforeFiles = $BeforeSnapshot.Files
        Files = $snapshot.Files
    }
}

function Get-PackageCacheProbeActivityUtc {
    param([object]$Entry, [object]$Snapshot)
    $probeActivityUtc = $Entry.ProbeLastActivityUtc
    if ($Snapshot.ChangedCount -le 0 -or -not $Snapshot.ChangedAtUtc) { return $probeActivityUtc }
    $writeUtc = ConvertTo-PackageCacheUtcDateTime $Snapshot.ChangedAtUtc
    $previousUtc = if ($Entry.ProbeLastActivityUtc) {
        ConvertTo-PackageCacheUtcDateTime $Entry.ProbeLastActivityUtc
    }
    else { $null }
    if ($null -eq $previousUtc -or $writeUtc -gt $previousUtc) {
        return $writeUtc.ToString('o')
    }
    $probeActivityUtc
}

function Update-PackageCacheProbeState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates only the in-memory observation state.')]
    param([object]$Entry, [object]$Snapshot, [datetime]$ObservedAtUtc = [datetime]::UtcNow)
    if (-not $Snapshot.Comparable) {
        $Entry.CompleteBaseline = $false
        $Entry.Files = @{}
        $Entry.PartialFiles = $null
        $unknownAt = if ($Entry.UnknownProbeActivityUtc) {
            ConvertTo-PackageCacheUtcDateTime $Entry.UnknownProbeActivityUtc
        }
        else { $null }
        if ($null -eq $unknownAt -or $ObservedAtUtc -gt $unknownAt) {
            $Entry.UnknownProbeActivityUtc = $ObservedAtUtc.ToUniversalTime().ToString('o')
        }
        return
    }

    $Entry.ProbeLastActivityUtc = Get-PackageCacheProbeActivityUtc -Entry $Entry -Snapshot $Snapshot
    if (-not $Entry.CompleteBaseline) {
        $changes = Get-PackageCacheSnapshotChange -Before $Entry.PartialFiles -After $Snapshot.BeforeFiles `
            -IgnoreNewFiles -ObservedAtUtc $ObservedAtUtc
        $latestWrite = $null
        foreach ($file in $Snapshot.BeforeFiles.Values) {
            $writeTime = ConvertTo-PackageCacheUtcDateTime $file.LastWriteUtc
            if ($null -eq $latestWrite -or $writeTime -gt $latestWrite) { $latestWrite = $writeTime }
        }
        if ($changes.Count -gt 0) {
            $Entry.LastActivityUtc = $ObservedAtUtc.ToUniversalTime().ToString('o')
            $Entry.NoActivitySinceUtc = $null
        }
        elseif (($Entry.UnknownProbeActivityUtc -or $Entry.UnknownTrackingActivityUtc) -and $latestWrite) {
            if ($Entry.UnknownProbeActivityUtc -and
                $latestWrite -gt (ConvertTo-PackageCacheUtcDateTime $Entry.UnknownProbeActivityUtc)) {
                $Entry.UnknownProbeActivityUtc = $latestWrite.ToString('o')
            }
            if ($Entry.UnknownTrackingActivityUtc -and
                $latestWrite -gt (ConvertTo-PackageCacheUtcDateTime $Entry.UnknownTrackingActivityUtc)) {
                $Entry.UnknownTrackingActivityUtc = $latestWrite.ToString('o')
            }
        }
        elseif ($latestWrite -and
            (-not $Entry.LastActivityUtc -or
                $latestWrite -gt (ConvertTo-PackageCacheUtcDateTime $Entry.LastActivityUtc))) {
            $Entry.LastActivityUtc = $latestWrite.ToString('o')
            $Entry.NoActivitySinceUtc = $null
        }
        $Entry.Files = $Snapshot.Files
        $Entry.CompleteBaseline = $true
        $Entry.PartialFiles = $null
        return
    }

    $files = Merge-PackageCacheFileSnapshot -Baseline $Entry.Files -Observed $Entry.PartialFiles
    if ($Snapshot.ChangedCount -gt 0) {
        foreach ($path in $Snapshot.AllChangedPaths) {
            $previous = Get-PackageCacheFileEntry -Files $files -Path $path
            $before = Get-PackageCacheFileEntry -Files $Snapshot.BeforeFiles -Path $path
            $unchangedBeforeProbe = (-not $previous -and -not $before) -or
                ($previous -and $before -and $previous.Length -eq $before.Length -and
                    (ConvertTo-PackageCacheUtcDateTime $previous.LastWriteUtc) -eq
                    (ConvertTo-PackageCacheUtcDateTime $before.LastWriteUtc))
            if (-not $unchangedBeforeProbe) { continue }
            $file = Get-PackageCacheFileEntry -Files $Snapshot.Files -Path $path
            if ($file) { $files[$path] = $file }
        }
    }
    $Entry.Files = $files
    $Entry.PartialFiles = $null
}

function Get-PackageCacheObservation {
    param(
        [string]$Key,
        [string]$Path,
        [hashtable]$State,
        [Diagnostics.Stopwatch]$Stopwatch,
        [int]$BudgetMilliseconds,
        [int]$EntryLimit,
        [datetime]$NowUtc,
        [int]$InactiveDays
    )

    $snapshot = Get-PackageCacheSnapshot -Path $Path -Stopwatch $Stopwatch `
        -BudgetMilliseconds $BudgetMilliseconds -EntryLimit $EntryLimit
    $storedEntry = Get-PackageCacheStateEntry -State $State -Key $Key
    $previousEntry = if ($storedEntry -and
        (Test-PackageCachePathEqual -Left $storedEntry.Path -Right $Path)) { $storedEntry } else { $null }
    $hasCompleteBaseline = $previousEntry -and $previousEntry.CompleteBaseline -eq $true
    $previousFiles = if ($previousEntry) {
        Merge-PackageCacheFileSnapshot -Baseline $previousEntry.Files -Observed $previousEntry.PartialFiles
    }
    else { $null }
    $changes = if ($previousEntry -and $hasCompleteBaseline) {
        Get-PackageCacheSnapshotChange -Before $previousFiles -After $snapshot.Files `
            -ObservedAtUtc $NowUtc
    }
    elseif ($previousEntry) {
        Get-PackageCacheSnapshotChange -Before $previousFiles -After $snapshot.Files `
            -IgnoreNewFiles -ObservedAtUtc $NowUtc
    }
    else { [pscustomobject]@{ Count = $null; Paths = @(); AllPaths = @(); ObservedAtUtc = $null } }
    $recentWriteCount = 0
    $latestWrite = $null

    foreach ($file in $snapshot.Files.GetEnumerator()) {
        $writeTime = ConvertTo-PackageCacheUtcDateTime $file.Value.LastWriteUtc
        if ($null -eq $latestWrite -or $writeTime -gt $latestWrite) { $latestWrite = $writeTime }
        if ($writeTime -ge $NowUtc.AddDays(-$InactiveDays)) { $recentWriteCount++ }
    }

    $firstObservedUtc = if ($previousEntry -and $previousEntry.FirstObservedUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.FirstObservedUtc
    }
    else { $NowUtc }
    $lastActivityUtc = if ($previousEntry -and $previousEntry.LastActivityUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.LastActivityUtc
    }
    elseif (-not $previousEntry) { $latestWrite }
    else { $null }
    $unknownProbeActivityUtc = if ($previousEntry -and $previousEntry.UnknownProbeActivityUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.UnknownProbeActivityUtc
    }
    else { $null }
    $unknownTrackingActivityUtc = if ($previousEntry -and $previousEntry.UnknownTrackingActivityUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.UnknownTrackingActivityUtc
    }
    else { $null }
    if (-not $hasCompleteBaseline -and $latestWrite) {
        if ($unknownProbeActivityUtc -or $unknownTrackingActivityUtc) {
            if ($unknownProbeActivityUtc -and $latestWrite -gt $unknownProbeActivityUtc) {
                $unknownProbeActivityUtc = $latestWrite
            }
            if ($unknownTrackingActivityUtc -and $latestWrite -gt $unknownTrackingActivityUtc) {
                $unknownTrackingActivityUtc = $latestWrite
            }
        }
        elseif ($null -eq $lastActivityUtc -or $latestWrite -gt $lastActivityUtc) {
            $lastActivityUtc = $latestWrite
        }
    }
    if ($changes.Count -gt 0 -and
        ($null -eq $lastActivityUtc -or $NowUtc -gt $lastActivityUtc)) {
        $lastActivityUtc = $NowUtc
    }
    $nextCompleteBaseline = [bool]($snapshot.Complete -or $hasCompleteBaseline)
    $nextFiles = if ($snapshot.Complete) { $snapshot.Files } else { @{} }
    $nextPartialFiles = $null
    if (-not $snapshot.Complete) {
        $trackedFiles = Merge-PackageCacheFileSnapshot -Baseline $previousFiles -Observed $snapshot.Files
        $trackingLimit = [Math]::Max($EntryLimit, @($previousFiles.Keys).Count)
        if ($trackedFiles.Count -gt $trackingLimit) {
            $nextCompleteBaseline = $false
            $nextPartialFiles = $snapshot.Files
            if ($null -eq $unknownTrackingActivityUtc -or $NowUtc -gt $unknownTrackingActivityUtc) {
                $unknownTrackingActivityUtc = $NowUtc
            }
        }
        elseif ($hasCompleteBaseline) { $nextFiles = $trackedFiles }
        else { $nextPartialFiles = $trackedFiles }
    }
    if ($snapshot.PathUnsafe) {
        $nextCompleteBaseline = $false
        $nextFiles = @{}
        $nextPartialFiles = $null
        if ($null -eq $unknownTrackingActivityUtc -or $NowUtc -gt $unknownTrackingActivityUtc) {
            $unknownTrackingActivityUtc = $NowUtc
        }
    }
    $noActivitySinceUtc = if ($lastActivityUtc) { $null }
    elseif ($previousEntry -and $previousEntry.NoActivitySinceUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.NoActivitySinceUtc
    }
    else { $firstObservedUtc }
    $probeActivityUnknown = $unknownProbeActivityUtc -and
        $unknownProbeActivityUtc -ge $NowUtc.AddDays(-$InactiveDays) -and
        (-not $lastActivityUtc -or $lastActivityUtc -lt $NowUtc.AddDays(-$InactiveDays))
    $trackingActivityUnknown = $unknownTrackingActivityUtc -and
        $unknownTrackingActivityUtc -ge $NowUtc.AddDays(-$InactiveDays) -and
        (-not $lastActivityUtc -or $lastActivityUtc -lt $NowUtc.AddDays(-$InactiveDays))
    $activityUnknown = $probeActivityUnknown -or $trackingActivityUnknown
    $inactive = if (-not $snapshot.Complete -or $activityUnknown) { $null }
    elseif ($lastActivityUtc) { $lastActivityUtc -lt $NowUtc.AddDays(-$InactiveDays) }
    else { $noActivitySinceUtc -lt $NowUtc.AddDays(-$InactiveDays) }
    $growth = if (-not $snapshot.Complete) { 'Incomplete' }
    elseif (-not $previousEntry) { 'FirstObservation' }
    elseif (-not $hasCompleteBaseline) { 'BaselineEstablished' }
    elseif ($changes.Count -gt 0) { 'ChangedSinceLastCheck' }
    else { 'NoChangeObserved' }

    $State.Caches[$Key] = [pscustomobject]@{
        Path = $Path
        CompleteBaseline = $nextCompleteBaseline
        Files = $nextFiles
        PartialFiles = $nextPartialFiles
        FirstObservedUtc = $firstObservedUtc.ToString('o')
        LastActivityUtc = if ($lastActivityUtc) { $lastActivityUtc.ToString('o') } else { $null }
        ProbeLastActivityUtc = if ($previousEntry) { $previousEntry.ProbeLastActivityUtc } else { $null }
        UnknownProbeActivityUtc = if ($unknownProbeActivityUtc) { $unknownProbeActivityUtc.ToString('o') } else { $null }
        UnknownTrackingActivityUtc = if ($unknownTrackingActivityUtc) { $unknownTrackingActivityUtc.ToString('o') } else { $null }
        NoActivitySinceUtc = if ($noActivitySinceUtc) { $noActivitySinceUtc.ToString('o') } else { $null }
    }

    [pscustomobject]@{
        Key = $Key
        Exists = $snapshot.Exists
        Complete = $snapshot.Complete
        PathUnsafe = [bool]$snapshot.PathUnsafe
        EntryCount = $snapshot.EntryCount
        Errors = $snapshot.Errors
        HasBaseline = [bool]$hasCompleteBaseline
        ChangedCount = if ($snapshot.Complete -and $hasCompleteBaseline) { $changes.Count } else { $null }
        ObservedChangedCount = $changes.Count
        ChangedPaths = @($changes.Paths)
        Growth = $growth
        RecentWriteCount = $recentWriteCount
        LastActivityUtc = if ($lastActivityUtc) { $lastActivityUtc.ToString('o') } else { $null }
        ProbeLastActivityUtc = if ($previousEntry) { $previousEntry.ProbeLastActivityUtc } else { $null }
        ActivityUnknown = [bool]$activityUnknown
        ProbeActivityUnknown = [bool]$probeActivityUnknown
        TrackingActivityUnknown = [bool]$trackingActivityUnknown
        Inactive = $inactive
    }
}

function ConvertTo-PackageCacheCommandLineArgument {
    param([string]$Argument)
    if ($Argument -notmatch '[\s"]') { return $Argument }

    $builder = [Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq '\') { $slashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (2 * $slashes + 1)))
            [void]$builder.Append('"')
            $slashes = 0
            continue
        }
        if ($slashes -gt 0) {
            [void]$builder.Append(('\' * $slashes))
            $slashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($slashes -gt 0) { [void]$builder.Append(('\' * (2 * $slashes))) }
    [void]$builder.Append('"')
    $builder.ToString()
}

function Invoke-PackageCacheProcessTreeTermination {
    param([Diagnostics.Process]$Process)

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $taskkillPath = Join-Path $env:SystemRoot 'System32\taskkill.exe'
        if (-not [IO.File]::Exists($taskkillPath)) {
            throw "Could not find taskkill.exe to stop process tree $($Process.Id)."
        }
        try {
            $taskkillOutput = @(& $taskkillPath /PID $Process.Id /T /F 2>&1)
            $taskkillExitCode = $LASTEXITCODE
        }
        catch {
            throw "Could not stop process tree $($Process.Id): $($_.Exception.Message)"
        }
        if ($taskkillExitCode -ne 0) {
            throw "Could not stop process tree $($Process.Id) (taskkill exit $taskkillExitCode): $($taskkillOutput -join ' ')"
        }
    }
    elseif (-not $Process.HasExited) {
        $Process.Kill()
    }

    if (-not $Process.WaitForExit(5000)) {
        throw "Timed-out process tree $($Process.Id) did not exit after termination."
    }
}

function Invoke-PackageCacheProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$WorkingDirectory,
        [int]$TimeoutSeconds = 20
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    if ([IO.Path]::GetExtension($FilePath) -in @('.cmd', '.bat')) {
        if ($FilePath -match '["\r\n]' -or @($Arguments | Where-Object { $_ -match '["\r\n]' }).Count -gt 0) {
            throw 'Batch command paths and arguments cannot contain quotes or line breaks.'
        }
        # Expand child-only variables inside quotes so cmd does not reinterpret path metacharacters.
        $startInfo.EnvironmentVariables['DOTFILES_PACKAGE_CACHE_EXECUTABLE'] = $FilePath
        $references = for ($index = 0; $index -lt $Arguments.Count; $index++) {
            $name = "DOTFILES_PACKAGE_CACHE_ARGUMENT_$index"
            $startInfo.EnvironmentVariables[$name] = [string]$Arguments[$index]
            '"%{0}%"' -f $name
        }
        $argumentLine = if ($references) { ' ' + (@($references) -join ' ') } else { '' }
        $startInfo.FileName = $env:ComSpec
        $startInfo.Arguments = '/d /v:off /s /c ""%DOTFILES_PACKAGE_CACHE_EXECUTABLE%"{0}"' -f $argumentLine
    }
    else {
        $argumentLine = (($Arguments | ForEach-Object {
            ConvertTo-PackageCacheCommandLineArgument ([string]$_)
        }) -join ' ')
        $startInfo.FileName = $FilePath
        $startInfo.Arguments = $argumentLine
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    if ($WorkingDirectory) { $startInfo.WorkingDirectory = $WorkingDirectory }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $false; Output = ''; Error = 'Process did not start.' }
        }
        $outputTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { Invoke-PackageCacheProcessTreeTermination -Process $process }
            catch {
                throw "Process timed out after $TimeoutSeconds seconds, and its process tree could not be stopped. $($_.Exception.Message)"
            }
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true; Output = ''; Error = "Timed out after $TimeoutSeconds seconds." }
        }
        $remaining = [int][Math]::Max(0, ($TimeoutSeconds * 1000) - $timer.ElapsedMilliseconds)
        if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($outputTask, $errorTask), $remaining)) {
            try { Invoke-PackageCacheProcessTreeTermination -Process $process }
            catch {
                throw "Process output streams timed out after $TimeoutSeconds seconds, and its process tree could not be stopped. $($_.Exception.Message)"
            }
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true; Output = ''; Error = "Output streams timed out after $TimeoutSeconds seconds." }
        }
        [pscustomobject]@{
            ExitCode = $process.ExitCode
            TimedOut = $false
            Output = $outputTask.Result.Trim()
            Error = $errorTask.Result.Trim()
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-PackageCacheManagerExecutable {
    param([string]$Manager)
    $name = switch ($Manager) {
        'NuGet' { 'dotnet' }
        'uv' { 'uv' }
        'npm' { 'npm.cmd' }
        'pip' { 'python' }
    }
    Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
}

function Remove-PackageCacheWorkspace {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Removes a temporary workspace created by the current check.')]
    param([string]$Path)

    $cleanupPath = $Path
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and -not $cleanupPath.StartsWith('\\?\')) {
        if (-not [IO.Path]::IsPathRooted($cleanupPath)) { $cleanupPath = [IO.Path]::GetFullPath($cleanupPath) }
        $cleanupPath = if ($cleanupPath.StartsWith('\\')) { '\\?\UNC\' + $cleanupPath.Substring(2) }
        else { '\\?\' + $cleanupPath }
    }
    if ([IO.Directory]::Exists($cleanupPath)) {
        Remove-Item -LiteralPath $cleanupPath -Recurse -Force -ErrorAction Stop
    }
}

function New-PackageCacheNuGetProbeProject {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates a temporary project inside the probe workspace.')]
    param([string]$Directory)
    $project = Join-Path $Directory 'CacheProbe.csproj'
    @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ManagePackageVersionsCentrally>false</ManagePackageVersionsCentrally>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Newtonsoft.Json" Version="13.0.3" />
  </ItemGroup>
</Project>
'@ | Set-Content -LiteralPath $project -Encoding UTF8 -ErrorAction Stop
    $project
}

function Get-PackageCacheEffectivePath {
    param([string]$Manager, [string]$Executable, [string]$WorkingDirectory, [string]$NuGetProjectPath)
    $arguments = switch ($Manager) {
        'NuGet' { @('nuget', 'locals', 'global-packages', '--list') }
        'uv' { @('cache', 'dir') }
        'npm' { @('config', 'get', 'cache') }
        'pip' { @('-m', 'pip', 'cache', 'dir') }
    }
    $result = Invoke-PackageCacheProcess -FilePath $Executable -Arguments $arguments `
        -WorkingDirectory $WorkingDirectory -TimeoutSeconds 10
    if ($result.TimedOut -or $result.ExitCode -ne 0) {
        return [pscustomobject]@{
            Path = $null
            Status = if ($result.TimedOut) { 'TimedOut' } else { 'QueryFailed' }
            Detail = if ($result.Error) { $result.Error } else { $result.Output }
        }
    }
    $path = $result.Output.Trim()
    if ($Manager -eq 'NuGet') {
        if ($path -match '(?im)global-packages:\s*(.+)$') { $path = $Matches[1].Trim() }
        else { $path = $null }

        $temporaryDirectory = $null
        try {
            try {
                if (-not $NuGetProjectPath) {
                    $temporaryDirectory = Join-Path $WorkingDirectory "dotfiles-cache-check-$([guid]::NewGuid().ToString('N'))"
                    [void][IO.Directory]::CreateDirectory($temporaryDirectory)
                    $NuGetProjectPath = New-PackageCacheNuGetProbeProject -Directory $temporaryDirectory
                }
            }
            catch {
                return [pscustomobject]@{
                    Path = $null; Status = 'QueryFailed'; Detail = "Could not evaluate NuGet restore settings: $($_.Exception.Message)"
                }
            }
            $evaluation = Invoke-PackageCacheProcess -FilePath $Executable `
                -Arguments @('msbuild', $NuGetProjectPath, '-getProperty:RestorePackagesPath', '-nologo') `
                -WorkingDirectory $WorkingDirectory -TimeoutSeconds 10
            if ($evaluation.TimedOut -or $evaluation.ExitCode -ne 0) {
                return [pscustomobject]@{
                    Path = $null
                    Status = if ($evaluation.TimedOut) { 'TimedOut' } else { 'QueryFailed' }
                    Detail = if ($evaluation.Error) { $evaluation.Error } else { $evaluation.Output }
                }
            }
            try {
                $restorePath = $evaluation.Output.Trim()
                if ($restorePath) {
                    if ($restorePath -match '[\r\n]') {
                        return [pscustomobject]@{
                            Path = $null; Status = 'Unparsed'; Detail = "Could not parse evaluated RestorePackagesPath: $restorePath"
                        }
                    }
                    if (-not [IO.Path]::IsPathRooted($restorePath)) {
                        $restorePath = [IO.Path]::GetFullPath(
                            [IO.Path]::Combine((Split-Path -Path $NuGetProjectPath -Parent), $restorePath)
                        )
                    }
                    $path = $restorePath
                }
            }
            catch {
                return [pscustomobject]@{
                    Path = $null; Status = 'QueryFailed'; Detail = "Could not evaluate NuGet restore settings: $($_.Exception.Message)"
                }
            }
        }
        finally {
            if ($temporaryDirectory) {
                try { Remove-PackageCacheWorkspace -Path $temporaryDirectory }
                catch { Write-Warning "Could not remove NuGet query workspace '$temporaryDirectory': $($_.Exception.Message)" }
            }
        }
    }
    elseif ($Manager -eq 'pip' -and $path -match '(?im)^Cache location:\s*(.+)$') {
        $path = $Matches[1].Trim()
    }
    if (-not $path) {
        return [pscustomobject]@{ Path = $null; Status = 'Unparsed'; Detail = $result.Output }
    }
    [pscustomobject]@{ Path = $path; Status = 'Queried'; Detail = $null }
}

function Get-PackageCacheProbeEvidence {
    param(
        [string]$Manager,
        [string]$Executable,
        [string]$TargetPath,
        [string]$WorkingDirectory,
        [string]$TemporaryDirectory
    )
    if ($Manager -eq 'NuGet') {
        $packageFile = Join-Path $TargetPath 'newtonsoft.json\13.0.3\newtonsoft.json.13.0.3.nupkg'
        return [pscustomobject]@{
            Exists = [IO.File]::Exists($packageFile)
            Detail = if ([IO.File]::Exists($packageFile)) { $null } else { "Expected package file was not found: $packageFile" }
        }
    }

    switch ($Manager) {
        'npm' {
            $result = Invoke-PackageCacheProcess -FilePath $Executable `
                -Arguments @('--cache', $TargetPath, 'cache', 'ls', 'is-number@7.0.0') `
                -WorkingDirectory $WorkingDirectory -TimeoutSeconds 10
            $exists = -not $result.TimedOut -and $result.ExitCode -eq 0 -and
                $result.Output -match '(?im)^make-fetch-happen:request-cache:https?://\S+/is-number(?:[/?#]|$)'
            return [pscustomobject]@{
                Exists = $exists
                Detail = if ($exists) { $null } else { 'The npm cache has no verified entry for is-number@7.0.0.' }
            }
        }
        'uv' {
            $verificationDirectory = Join-Path $TemporaryDirectory 'uv-cache-verification'
            [void][IO.Directory]::CreateDirectory($verificationDirectory)
            $result = Invoke-PackageCacheProcess -FilePath $Executable `
                -Arguments @('--cache-dir', $TargetPath, 'pip', 'install', '--offline', '--no-deps',
                    '--only-binary=:all:', '--target', $verificationDirectory, 'packaging==24.2') `
                -WorkingDirectory $WorkingDirectory -TimeoutSeconds 20
            $exists = -not $result.TimedOut -and $result.ExitCode -eq 0
            return [pscustomobject]@{
                Exists = $exists
                Detail = if ($exists) { $null } else { "uv could not verify packaging==24.2 from the target cache. $($result.Error)" }
            }
        }
        'pip' {
            $verificationDirectory = Join-Path $TemporaryDirectory 'pip-cache-verification'
            [void][IO.Directory]::CreateDirectory($verificationDirectory)
            $result = Invoke-PackageCacheProcess -FilePath $Executable `
                -Arguments @('-m', 'pip', 'download', '--cache-dir', $TargetPath, '--no-deps',
                    '--only-binary=:all:', '--dest', $verificationDirectory, 'packaging==24.2', '-v') `
                -WorkingDirectory $WorkingDirectory -TimeoutSeconds 20
            $exists = -not $result.TimedOut -and $result.ExitCode -eq 0 -and
                $result.Output -match '(?im)^\s*Using cached\s+.*packaging-24\.2-[^\s/?#]+\.whl(?=$|[\s?#])'
            return [pscustomobject]@{
                Exists = $exists
                Detail = if ($exists) { $null } else { 'pip did not confirm a cached packaging==24.2 artifact in the target cache.' }
            }
        }
    }
    [pscustomobject]@{ Exists = $false; Detail = "No cache-evidence check is defined for $Manager." }
}

function Invoke-PackageCacheFunctionalProbe {
    param(
        [string]$Manager,
        [string]$Executable,
        [string]$TargetPath,
        [string]$WorkingDirectory = (Get-Location).Path
    )

    $temporaryDirectory = Join-Path $WorkingDirectory "dotfiles-cache-check-$([guid]::NewGuid().ToString('N'))"
    try {
        try { [void][IO.Directory]::CreateDirectory($temporaryDirectory) }
        catch {
            return [pscustomobject]@{
                Status = 'Failed'
                CommandStatus = 'NotRun'
                CacheEvidenceStatus = 'NotChecked'
                Detail = "Could not create temporary probe workspace under '$WorkingDirectory': $($_.Exception.Message)"
            }
        }
        switch ($Manager) {
            'NuGet' {
                try { $project = New-PackageCacheNuGetProbeProject -Directory $temporaryDirectory }
                catch {
                    return [pscustomobject]@{
                        Status = 'Failed'
                        CommandStatus = 'NotRun'
                        CacheEvidenceStatus = 'NotChecked'
                        Detail = "Could not create NuGet probe project: $($_.Exception.Message)"
                    }
                }
                $effective = Get-PackageCacheEffectivePath -Manager NuGet -Executable $Executable `
                    -WorkingDirectory $WorkingDirectory -NuGetProjectPath $project
                if ($effective.Status -ne 'Queried' -or
                    -not (Test-PackageCachePathEqual -Left $effective.Path -Right $TargetPath)) {
                    return [pscustomobject]@{
                        Status = if ($effective.Status -eq 'Queried') { 'NotRunMismatch' } else { 'NotRun' }
                        CommandStatus = 'NotRun'
                        CacheEvidenceStatus = 'NotChecked'
                        EffectiveConfigStatus = if ($effective.Status -eq 'Queried') { 'Mismatch' } else { $effective.Status }
                        EffectivePath = $effective.Path
                        Detail = if ($effective.Status -eq 'Queried') {
                            "NuGet restore would use '$($effective.Path)' instead of '$TargetPath'."
                        }
                        else { $effective.Detail }
                    }
                }
                $arguments = @('restore', $project, '-p:NuGetAudit=false', '--disable-parallel')
            }
            'uv' {
                $arguments = @('--cache-dir', $TargetPath, 'pip', 'install', '--no-deps',
                    '--only-binary=:all:', '--target', $temporaryDirectory, 'packaging==24.2')
            }
            'npm' {
                $arguments = @('--cache', $TargetPath, 'view', 'is-number@7.0.0', 'version',
                    '--ignore-scripts', '--no-audit', '--fund=false')
            }
            'pip' {
                $arguments = @('-m', 'pip', 'download', '--cache-dir', $TargetPath, '--no-deps',
                    '--only-binary=:all:', '--dest', $temporaryDirectory, 'packaging==24.2')
            }
        }
        $result = Invoke-PackageCacheProcess -FilePath $Executable -Arguments $arguments `
            -WorkingDirectory $WorkingDirectory -TimeoutSeconds 30
        $commandStatus = if ($result.TimedOut) { 'TimedOut' }
        elseif ($result.ExitCode -ne 0) { 'Failed' }
        else { 'Passed' }
        $cacheEvidence = if ($commandStatus -eq 'Passed') {
            Get-PackageCacheProbeEvidence -Manager $Manager -Executable $Executable `
                -TargetPath $TargetPath -WorkingDirectory $WorkingDirectory `
                -TemporaryDirectory $temporaryDirectory
        }
        else { [pscustomobject]@{ Exists = $false; Detail = 'Cache evidence was not checked because the probe command did not succeed.' } }
        [pscustomobject]@{
            Status = if ($commandStatus -ne 'Passed') { $commandStatus }
            elseif (-not $cacheEvidence.Exists) { 'CacheUnverified' }
            else { 'Passed' }
            CommandStatus = $commandStatus
            CacheEvidenceStatus = if ($commandStatus -ne 'Passed') { 'NotChecked' }
            elseif ($cacheEvidence.Exists) { 'Verified' }
            else { 'Unverified' }
            Detail = if ($result.Error) { $result.Error }
            elseif (-not $cacheEvidence.Exists) { $cacheEvidence.Detail }
            else { $result.Output }
        }
    }
    finally {
        if ($temporaryDirectory) {
            try { Remove-PackageCacheWorkspace -Path $temporaryDirectory }
            catch { Write-Warning "Could not remove package-cache probe workspace '$temporaryDirectory': $($_.Exception.Message)" }
        }
    }
}
