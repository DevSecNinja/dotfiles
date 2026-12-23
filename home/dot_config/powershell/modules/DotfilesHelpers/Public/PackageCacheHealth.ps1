. (Join-Path $PSScriptRoot '..\Private\PackageCacheHealth.ps1')

function Invoke-PackageCacheHealthCheck {
    [CmdletBinding()]
    param(
        [switch]$Quick,
        [switch]$ApplyCheck,
        [ValidateRange(0, 8760)]
        [int]$IntervalHours = 24,
        [ValidateRange(1, 3650)]
        [int]$InactiveDays = 30,
        [ValidateRange(1, 60000)]
        [int]$BudgetMilliseconds = 2000,
        [ValidateRange(1, 20000)]
        [int]$EntryLimit = 2000,
        [IO.FileStream]$StateLock
    )

    if (-not $Quick) {
        if (-not $PSBoundParameters.ContainsKey('BudgetMilliseconds')) { $BudgetMilliseconds = 10000 }
        if (-not $PSBoundParameters.ContainsKey('EntryLimit')) { $EntryLimit = 20000 }
    }

    $now = [datetime]::UtcNow
    $statePath = Get-PackageCacheStatePath
    $state = Read-PackageCacheState -Path $statePath
    if ($ApplyCheck) {
        if ($IntervalHours -eq 0) {
            return @(Get-PackageCacheManagerName | ForEach-Object {
                [pscustomobject]@{ Manager = $_; RunStatus = 'Disabled' }
            })
        }
        if ($state.LastQuickCheckUtc) {
            try {
                $lastRun = ConvertTo-PackageCacheUtcDateTime $state.LastQuickCheckUtc
                if ($now -lt $lastRun.AddHours($IntervalHours)) {
                    return @(Get-PackageCacheManagerName | ForEach-Object {
                        [pscustomobject]@{ Manager = $_; RunStatus = 'Throttled'; LastRunUtc = $lastRun }
                    })
                }
            }
            catch {
                Write-Warning "Package-cache health throttle timestamp is invalid; running a fresh check. $($_.Exception.Message)"
            }
        }
    }

    $drives = @(Get-DevDrivePath)
    if ($drives.Count -eq 0) {
        if ($ApplyCheck) {
            $state.LastQuickCheckUtc = $now.ToString('o')
            Write-PackageCacheState -Path $statePath -State $state -StateLock $StateLock
        }
        return @(Get-PackageCacheManagerName | ForEach-Object {
            [pscustomobject]@{ Manager = $_; RunStatus = 'NoDevDrive' }
        })
    }

    $root = Join-Path (Join-Path $drives[0] 'packages') ([Environment]::UserName)
    $caches = @(Get-DevDrivePackageCacheDefinition -Root $root)
    $pathBudget = [int][Math]::Max(50, [Math]::Floor($BudgetMilliseconds / ($caches.Count * 2)))
    $observations = @{}
    foreach ($cache in $caches) {
        $driveKey = "$($cache.Manager):D"
        $oldKey = "$($cache.Manager):C"
        $driveTimer = [Diagnostics.Stopwatch]::StartNew()
        $observations[$driveKey] = Get-PackageCacheObservation -Key $driveKey -Path $cache.TargetPath `
            -State $state -Stopwatch $driveTimer -BudgetMilliseconds $pathBudget `
            -EntryLimit $EntryLimit -NowUtc $now -InactiveDays $InactiveDays
        $oldTimer = [Diagnostics.Stopwatch]::StartNew()
        $observations[$oldKey] = Get-PackageCacheObservation -Key $oldKey -Path $cache.DefaultPath `
            -State $state -Stopwatch $oldTimer -BudgetMilliseconds $pathBudget `
            -EntryLimit $EntryLimit -NowUtc $now -InactiveDays $InactiveDays
    }

    $workingDirectory = (Get-Location).Path
    $results = foreach ($cache in $caches) {
        $driveObservation = $observations["$($cache.Manager):D"]
        $oldObservation = $observations["$($cache.Manager):C"]
        $userValue = Get-PackageCacheEnvironmentValue -Name $cache.Variable
        $processValue = [Environment]::GetEnvironmentVariable($cache.Variable, 'Process')
        $userMatches = Test-PackageCachePathEqual -Left $userValue -Right $cache.TargetPath
        $processMatches = Test-PackageCachePathEqual -Left $processValue -Right $cache.TargetPath
        $effectivePath = $null
        $effectiveStatus = 'NotQueried'
        $probeStatus = 'NotRun'
        $probeCommandStatus = 'NotRun'
        $probeCacheEvidenceStatus = 'NotChecked'
        $probeDCacheWrites = $null
        $probeOldCacheWrites = $null
        $probeDriveLastActivityUtc = $driveObservation.ProbeLastActivityUtc
        $probeOldLastActivityUtc = $oldObservation.ProbeLastActivityUtc
        $messages = [Collections.Generic.List[string]]::new()

        if (-not $userMatches) { $messages.Add("User $($cache.Variable) is '$userValue', expected '$($cache.TargetPath)'.") }
        if (-not $processMatches) { $messages.Add("Process $($cache.Variable) is '$processValue', expected '$($cache.TargetPath)'.") }
        if ($oldObservation.Growth -eq 'ChangedSinceLastCheck') {
            $changedPaths = $oldObservation.ChangedPaths -join ', '
            $messages.Add("The old C: cache at '$($cache.DefaultPath)' changed since its previous observation. Files: $changedPaths")
        }
        elseif ($oldObservation.ObservedChangedCount -gt 0) {
            $changedPaths = $oldObservation.ChangedPaths -join ', '
            $messages.Add("The bounded scan observed $($oldObservation.ObservedChangedCount) changed file(s) in the old C: cache at '$($cache.DefaultPath)': $changedPaths")
        }
        if ($oldObservation.RecentWriteCount -gt 0) {
            $messages.Add("$($oldObservation.RecentWriteCount) old-cache file(s) have write timestamps within $InactiveDays days.")
        }
        if (-not $driveObservation.Complete -or -not $oldObservation.Complete) {
            $scanErrors = @($driveObservation.Errors + $oldObservation.Errors)
            if ($scanErrors.Count -gt 0) {
                $messages.Add("Cache scan incomplete: $($scanErrors -join '; ')")
            }
        }

        if (-not $Quick) {
            $manager = if (-not $driveObservation.PathUnsafe) {
                Get-PackageCacheManagerExecutable -Manager $cache.Manager
            }
            if ($driveObservation.PathUnsafe) {
                $effectiveStatus = 'UnsafePath'
                $probeStatus = 'NotRunUnsafePath'
                $messages.Add('The Dev Drive cache path could not be inspected safely; its effective query and functional probe were skipped.')
            }
            elseif (-not $manager) {
                $effectiveStatus = 'Unavailable'
                $probeStatus = 'Unavailable'
                $probeCommandStatus = 'Unavailable'
                $messages.Add("$($cache.Manager) command is not installed or not on PATH.")
            }
            else {
                $probePathBudget = $pathBudget
                $probe = $null
                $unsafeDriveSnapshot = $null
                try {
                    $probeDriveBefore = Get-PackageCacheSnapshot -Path $cache.TargetPath `
                        -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                        -BudgetMilliseconds $probePathBudget -EntryLimit $EntryLimit
                    $probeOldBefore = Get-PackageCacheSnapshot -Path $cache.DefaultPath `
                        -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                        -BudgetMilliseconds $probePathBudget -EntryLimit $EntryLimit
                    if ($probeDriveBefore.PathUnsafe) {
                        $unsafeDriveSnapshot = $probeDriveBefore
                    }
                    else {
                        $effective = Get-PackageCacheEffectivePath -Manager $cache.Manager `
                            -Executable $manager.Source -WorkingDirectory $workingDirectory
                        $effectiveStatus = $effective.Status
                        $effectivePath = $effective.Path
                        if ($effective.Status -ne 'Queried') {
                            $messages.Add("$($cache.Manager) effective cache query: $($effective.Status). $($effective.Detail)")
                        }
                        elseif (-not (Test-PackageCachePathEqual -Left $effective.Path -Right $cache.TargetPath)) {
                            $effectiveStatus = 'Mismatch'
                            $messages.Add("$($cache.Manager) reports effective cache '$($effective.Path)', expected '$($cache.TargetPath)'.")
                            $probeStatus = 'NotRunMismatch'
                        }
                        else {
                            $probe = Invoke-PackageCacheFunctionalProbe -Manager $cache.Manager `
                                -Executable $manager.Source -TargetPath $cache.TargetPath `
                                -WorkingDirectory $workingDirectory
                            $probeStatus = $probe.Status
                            $probeCommandStatus = $probe.CommandStatus
                            $probeCacheEvidenceStatus = $probe.CacheEvidenceStatus
                            if ($probe.EffectiveConfigStatus) {
                                $effectiveStatus = $probe.EffectiveConfigStatus
                                $effectivePath = $probe.EffectivePath
                            }
                        }

                        $probeDriveChanges = Get-PackageCacheSnapshotAfterProbe `
                            -Path $cache.TargetPath -BeforeSnapshot $probeDriveBefore `
                            -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                            -BudgetMilliseconds $probePathBudget -EntryLimit $EntryLimit
                        $probeOldChanges = Get-PackageCacheSnapshotAfterProbe `
                            -Path $cache.DefaultPath -BeforeSnapshot $probeOldBefore `
                            -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                            -BudgetMilliseconds $probePathBudget -EntryLimit $EntryLimit
                        if ($probeDriveChanges.PathUnsafe) { $unsafeDriveSnapshot = $probeDriveChanges }
                        if ($state.Caches.ContainsKey("$($cache.Manager):D")) {
                            $driveState = $state.Caches["$($cache.Manager):D"]
                            Update-PackageCacheProbeState -Entry $driveState -Snapshot $probeDriveChanges
                            if (-not $probeDriveChanges.Comparable -and
                                (-not $driveObservation.LastActivityUtc -or
                                    (ConvertTo-PackageCacheUtcDateTime $driveObservation.LastActivityUtc) -lt $now.AddDays(-$InactiveDays))) {
                                $driveObservation.ActivityUnknown = $true
                                $driveObservation.ProbeActivityUnknown = $true
                                $driveObservation.Inactive = $null
                            }
                            $probeDriveLastActivityUtc = $driveState.ProbeLastActivityUtc
                        }
                        if ($state.Caches.ContainsKey("$($cache.Manager):C")) {
                            $oldState = $state.Caches["$($cache.Manager):C"]
                            Update-PackageCacheProbeState -Entry $oldState -Snapshot $probeOldChanges
                            if (-not $probeOldChanges.Comparable) {
                                $oldObservation.ActivityUnknown = $true
                                $oldObservation.ProbeActivityUnknown = $true
                            }
                            $probeOldLastActivityUtc = $oldState.ProbeLastActivityUtc
                        }
                        $probeDCacheWrites = $probeDriveChanges.ChangedCount
                        $probeOldCacheWrites = $probeOldChanges.ChangedCount
                        if ($null -eq $probeDCacheWrites) {
                            $messages.Add('Dev Drive cache changes during the query/probe window are unknown because the before/after snapshots were incomplete.')
                        }
                        elseif ($probeDCacheWrites -gt 0) {
                            $messages.Add("Observed $probeDCacheWrites file(s) change in the Dev Drive cache during the query/probe window.")
                        }
                        if ($null -eq $probeOldCacheWrites) {
                            $messages.Add('Old C: cache changes during the query/probe window are unknown because the before/after snapshots were incomplete.')
                        }
                        elseif ($probeOldCacheWrites -gt 0) {
                            $messages.Add("Observed $probeOldCacheWrites file(s) change in the old C: cache during the query/probe window.")
                        }
                        if (-not $probeDriveBefore.Complete -or -not $probeOldBefore.Complete -or
                            -not $probeDriveChanges.Complete -or -not $probeOldChanges.Complete) {
                            $messages.Add('A before/after query/probe snapshot was incomplete; write locations may be unknown.')
                        }
                        if ($probe -and $probe.Status -eq 'CacheUnverified') {
                            $messages.Add("$($cache.Manager) command succeeded, but cache-specific evidence is unverified. $($probe.Detail)")
                        }
                        elseif ($probe -and $probe.Status -ne 'Passed') {
                            $messages.Add("$($cache.Manager) functional probe $($probe.Status). $($probe.Detail)")
                        }
                    }
                }
                catch {
                    $probeFailure = $_
                    foreach ($key in @("$($cache.Manager):D", "$($cache.Manager):C")) {
                        if ($state.Caches.ContainsKey($key)) {
                            Update-PackageCacheProbeState -Entry $state.Caches[$key] `
                                -Snapshot ([pscustomobject]@{ Comparable = $false })
                        }
                    }
                    try { Write-PackageCacheState -Path $statePath -State $state -StateLock $StateLock }
                    catch {
                        throw "Package-cache query or probe failed: $($probeFailure.Exception.Message) State could not be saved: $($_.Exception.Message)"
                    }
                    throw $probeFailure
                }
                if ($unsafeDriveSnapshot) {
                    $driveObservation.Complete = $false
                    $driveObservation.PathUnsafe = $true
                    $driveObservation.Inactive = $null
                    $driveObservation.ActivityUnknown = $true
                    $driveObservation.TrackingActivityUnknown = $true
                    $driveObservation.Errors = @($driveObservation.Errors + $unsafeDriveSnapshot.Errors)
                    if ($state.Caches.ContainsKey("$($cache.Manager):D")) {
                        $driveState = $state.Caches["$($cache.Manager):D"]
                        $driveState.CompleteBaseline = $false
                        $driveState.Files = @{}
                        $driveState.PartialFiles = $null
                        $driveState.UnknownTrackingActivityUtc = [datetime]::UtcNow.ToString('o')
                    }
                    $effectiveStatus = 'UnsafePath'
                    $probeStatus = if ($probe) { 'UnsafePath' } else { 'NotRunUnsafePath' }
                    if ($probeCacheEvidenceStatus -eq 'Verified') { $probeCacheEvidenceStatus = 'Unverified' }
                    $messages.Add("The Dev Drive cache path could not be inspected safely. $($unsafeDriveSnapshot.Errors -join '; ')")
                }
            }
        }

        if ($driveObservation.Inactive -eq $true) {
            $messages.Add("No cache writes observed within $InactiveDays days; review for cleanup.")
        }
        if ($driveObservation.ProbeActivityUnknown -or $oldObservation.ProbeActivityUnknown) {
            $messages.Add('Activity is uncertain after an incomplete probe snapshot; inactivity cannot yet be established.')
        }
        if ($driveObservation.TrackingActivityUnknown -or $oldObservation.TrackingActivityUnknown) {
            $messages.Add('Activity is uncertain because the bounded observation history was reset; inactivity cannot yet be established.')
        }
        $probeDriveActivityRecent = $probeDriveLastActivityUtc -and
            (ConvertTo-PackageCacheUtcDateTime $probeDriveLastActivityUtc) -ge $now.AddDays(-$InactiveDays)
        [pscustomobject]@{
            Manager = $cache.Manager
            TargetPath = $cache.TargetPath
            UserPath = $userValue
            UserConfigStatus = if ($userMatches) { 'Match' } else { 'Mismatch' }
            ProcessPath = $processValue
            ProcessConfigStatus = if ($processMatches) { 'Match' } else { 'Mismatch' }
            EffectivePath = $effectivePath
            EffectiveConfigStatus = $effectiveStatus
            ProbeStatus = $probeStatus
            ProbeCommandStatus = $probeCommandStatus
            ProbeCacheEvidenceStatus = $probeCacheEvidenceStatus
            ProbeDCacheWrites = $probeDCacheWrites
            ProbeOldCacheWrites = $probeOldCacheWrites
            DriveLastActivityUtc = $driveObservation.LastActivityUtc
            DriveProbeLastActivityUtc = $probeDriveLastActivityUtc
            DriveActivityStatus = if ($driveObservation.PathUnsafe) { 'UnknownIncompleteScan' }
            elseif ($driveObservation.RecentWriteCount -gt 0 -and -not $driveObservation.Complete) {
                'RecentWritesObservedIncompleteScan'
            }
            elseif (-not $driveObservation.Complete) { 'UnknownIncompleteScan' }
            elseif ($driveObservation.TrackingActivityUnknown) { 'UnknownTrackingWindow' }
            elseif ($driveObservation.ActivityUnknown) { 'UnknownProbeWindow' }
            elseif ($driveObservation.Inactive -eq $true -and $probeDriveActivityRecent) { 'InactiveProbeWritesObserved' }
            elseif ($driveObservation.Inactive -eq $true) { 'Inactive' }
            elseif ($driveObservation.LastActivityUtc) { 'ActiveByWriteTimestamp' }
            elseif ($probeDriveActivityRecent) { 'ProbeWritesObserved' }
            else { 'NoWritesObserved' }
            OldCachePath = $cache.DefaultPath
            OldCacheStatus = $oldObservation.Growth
            OldCacheChangedFiles = $oldObservation.ChangedCount
            OldCacheObservedChangedFiles = $oldObservation.ObservedChangedCount
            OldCacheChangedPaths = $oldObservation.ChangedPaths
            OldCacheRecentWriteFiles = $oldObservation.RecentWriteCount
            OldCacheLastActivityUtc = $oldObservation.LastActivityUtc
            OldCacheProbeLastActivityUtc = $probeOldLastActivityUtc
            ScanErrors = @($driveObservation.Errors + $oldObservation.Errors)
            ScanStatus = if ($driveObservation.Complete -and $oldObservation.Complete) { 'Complete' } else { 'Incomplete' }
            StateSaveStatus = 'Pending'
            StateSaveError = $null
            Messages = @($messages)
        }
    }

    if ($ApplyCheck) {
        $state.LastQuickCheckUtc = $now.ToString('o')
    }
    try {
        Write-PackageCacheState -Path $statePath -State $state -StateLock $StateLock
        foreach ($result in $results) { $result.StateSaveStatus = 'Saved' }
    }
    catch {
        $stateSaveError = "Package-cache results were completed, but state was not saved to '$statePath': $($_.Exception.Message)"
        Write-Warning $stateSaveError
        foreach ($result in $results) {
            $result.StateSaveStatus = 'Failed'
            $result.StateSaveError = $stateSaveError
            $result.Messages = @($result.Messages + $stateSaveError)
        }
    }

    @($results)
}

function Test-DevDrivePackageCache {
    <#
    .SYNOPSIS
        Checks Windows package-cache configuration, activity and functionality.
    .DESCRIPTION
        The default full check queries installed managers and performs bounded,
        no-install package probes. Use -Quick for a filesystem-only check.
        -ApplyCheck enables the daily throttle used by chezmoi's apply script.
    .PARAMETER InactiveDays
        Number of days without observed cache writes before marking it inactive.
    .PARAMETER IntervalHours
        Minimum interval between apply-time checks. Zero disables that check.
    #>
    [CmdletBinding()]
    param(
        [switch]$Quick,
        [switch]$ApplyCheck,
        [ValidateRange(0, 8760)]
        [int]$IntervalHours = 24,
        [ValidateRange(1, 3650)]
        [int]$InactiveDays = 30,
        [ValidateRange(1, 60000)]
        [int]$BudgetMilliseconds = 2000,
        [ValidateRange(1, 20000)]
        [int]$EntryLimit = 2000
    )

    if ($ApplyCheck -and $IntervalHours -eq 0) {
        return @(Get-PackageCacheManagerName | ForEach-Object {
            [pscustomobject]@{ Manager = $_; RunStatus = 'Disabled' }
        })
    }

    $statePath = Get-PackageCacheStatePath
    if (-not $statePath) {
        throw 'LOCALAPPDATA is not set; the package-cache health check cannot run without a state lock.'
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Path $statePath -Parent))
    try {
        $stateLock = [IO.File]::Open("$statePath.lock", [IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    }
    catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xffff) -notin @(32, 33)) { throw }
        if ($ApplyCheck) {
            return @(Get-PackageCacheManagerName | ForEach-Object {
                [pscustomobject]@{ Manager = $_; RunStatus = 'Busy' }
            })
        }
        throw 'Another package-cache health check is already running. Retry after it completes.'
    }
    try {
        Invoke-PackageCacheHealthCheck @PSBoundParameters -StateLock $stateLock
    }
    finally {
        $stateLock.Dispose()
    }
}
