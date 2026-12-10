#Requires -Version 5.1

BeforeAll {
    $repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $repo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\DevDrive.ps1')
    . (Join-Path $repo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\PackageCache.ps1')
    . (Join-Path $repo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\PackageCacheHealth.ps1')
    # A stub prevents these tests from ever executing the native migration tool.
    function robocopy.exe {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Bound for ParameterFilter assertions')]
        param($Source, $Destination, [Parameter(ValueFromRemainingArguments)][string[]]$Options)
    }
}

Describe 'Dev Drive package caches' -Tag Unit {
    BeforeEach {
        Mock Test-DevDriveSupported { $true }
        Mock Get-DevDrivePath { @('D:\') }
        Mock Join-Path { "$($Path.TrimEnd('\'))\$ChildPath" }
        Mock New-Item {}
        Mock Get-PackageCacheEnvironmentValue { $null }
        Mock Set-PackageCacheEnvironmentValue {}
        Mock Test-Path { $true }
        Mock Get-Item { [pscustomobject]@{ Attributes = [IO.FileAttributes]::Directory; Parent = $null } }
        Mock Read-Host { 'no' }
        Mock robocopy.exe { $global:LASTEXITCODE = 1 }
    }

    Describe 'Dev Drive package-cache health checks' -Tag Unit {
        BeforeAll {
            $script:HealthRepo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
            . (Join-Path $script:HealthRepo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\PackageCache.ps1')
            . (Join-Path $script:HealthRepo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\PackageCacheHealth.ps1')
        }

        BeforeEach {
            $script:OriginalLocalAppData = $env:LOCALAPPDATA
            $script:OriginalUserProfile = $env:USERPROFILE
            $script:HealthTestRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $env:LOCALAPPDATA = Join-Path $script:HealthTestRoot 'LocalAppData'
            $env:USERPROFILE = Join-Path $script:HealthTestRoot 'UserProfile'
            $script:TestDriveRoot = Join-Path $script:HealthTestRoot 'DevDrive'
            foreach ($directory in @($env:LOCALAPPDATA, $env:USERPROFILE, $script:TestDriveRoot)) {
                [void][IO.Directory]::CreateDirectory($directory)
            }
            $script:CacheRoot = Join-Path (Join-Path $script:TestDriveRoot 'packages') ([Environment]::UserName)
            $script:Definitions = @(Get-DevDrivePackageCacheDefinition -Root $script:CacheRoot)
            $script:ExpectedPaths = @{}
            $script:OriginalProcessValues = @{}
            foreach ($cache in $script:Definitions) {
                $script:ExpectedPaths[$cache.Variable] = $cache.TargetPath
                $script:OriginalProcessValues[$cache.Variable] =
                    [Environment]::GetEnvironmentVariable($cache.Variable, 'Process')
                [Environment]::SetEnvironmentVariable($cache.Variable, $cache.TargetPath, 'Process')
            }
            Mock Get-DevDrivePath { @($script:TestDriveRoot) }
            Mock Get-PackageCacheEnvironmentValue { $script:ExpectedPaths[$Name] }
            Mock Test-Path {
                if ($PathType -eq 'Container') { [IO.Directory]::Exists($LiteralPath) }
                elseif ($PathType -eq 'Leaf') { [IO.File]::Exists($LiteralPath) }
                else { [IO.File]::Exists($LiteralPath) -or [IO.Directory]::Exists($LiteralPath) }
            }
        }

        AfterEach {
            $env:LOCALAPPDATA = $script:OriginalLocalAppData
            $env:USERPROFILE = $script:OriginalUserProfile
            foreach ($variable in $script:OriginalProcessValues.Keys) {
                [Environment]::SetEnvironmentVariable($variable, $script:OriginalProcessValues[$variable], 'Process')
            }
        }

        It 'reports matching user and process configuration and establishes a first-scan baseline' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'package.nupkg') -Value 'cached'

            $result = @(Test-DevDrivePackageCache -Quick)

            $result.Count | Should -Be 4
            $result[0].UserConfigStatus | Should -Be 'Match'
            $result[0].ProcessConfigStatus | Should -Be 'Match'
            $result[0].OldCacheStatus | Should -Be 'FirstObservation'
            (Join-Path $env:LOCALAPPDATA 'dotfiles\package-cache-health.json') | Should -Exist
        }

        It 'detects old-cache writes between complete scans' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.DefaultPath)
            $oldFile = Join-Path $cache.DefaultPath 'old-package.nupkg'
            Set-Content -LiteralPath $oldFile -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($oldFile, [datetime]::UtcNow.AddDays(-40))
            Test-DevDrivePackageCache -Quick | Out-Null

            Set-Content -LiteralPath $oldFile -Value 'newly-written'
            [IO.File]::SetLastWriteTimeUtc($oldFile, [datetime]::UtcNow)
            $result = @(Test-DevDrivePackageCache -Quick)

            $result[0].OldCacheStatus | Should -Be 'ChangedSinceLastCheck'
            $result[0].OldCacheChangedFiles | Should -Be 1
            $result[0].OldCacheRecentWriteFiles | Should -Be 1
        }

        It 'does not rediscover unchanged files after reloading the saved state' {
            $cache = $script:Definitions[0]
            foreach ($path in @($cache.TargetPath, $cache.DefaultPath)) {
                [void][IO.Directory]::CreateDirectory($path)
                $file = Join-Path $path 'old-package.nupkg'
                Set-Content -LiteralPath $file -Value 'unchanged'
                [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            }

            $first = @(Test-DevDrivePackageCache -Quick)
            $again = @(Test-DevDrivePackageCache -Quick)

            $again[0].DriveLastActivityUtc | Should -Be $first[0].DriveLastActivityUtc
            $again[0].OldCacheStatus | Should -Be 'NoChangeObserved'
            $again[0].OldCacheChangedFiles | Should -Be 0
        }

        It 'marks caches with no recent file writes as inactive' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'old-package.nupkg'
            Set-Content -LiteralPath $file -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))

            $result = @(Test-DevDrivePackageCache -Quick -InactiveDays 30)

            $result[0].DriveActivityStatus | Should -Be 'Inactive'
        }

        It 'establishes a new baseline when the configured cache path changes' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'existing-package.nupkg'
            Set-Content -LiteralPath $file -Value 'cached'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            $state = @{
                Caches = @{
                    'NuGet:D' = [pscustomobject]@{
                        Path = 'E:\packages\old-nuget'
                        Files = @{}
                        CompleteBaseline = $true
                        FirstObservedUtc = [datetime]::UtcNow.AddDays(-60).ToString('o')
                        LastActivityUtc = [datetime]::UtcNow.ToString('o')
                        NoActivitySinceUtc = $null
                    }
                }
            }

            $result = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30

            $result.Growth | Should -Be 'FirstObservation'
            $result.HasBaseline | Should -BeFalse
            $result.ChangedCount | Should -BeNullOrEmpty
            $state.Caches['NuGet:D'].Path | Should -Be $cache.TargetPath
            $result.Inactive | Should -BeTrue
        }

        It 'counts a confirmed file change as recent activity even when its timestamp is old' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'stale-timestamp.nupkg'
            Set-Content -LiteralPath $file -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            $state = @{ Caches = @{} }
            $initial = [datetime]::UtcNow.AddMinutes(-1)
            Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $initial -InactiveDays 30 | Out-Null

            Set-Content -LiteralPath $file -Value 'a confirmed content change'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            $observedAt = [datetime]::UtcNow
            $result = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $observedAt -InactiveDays 30

            $result.ChangedCount | Should -Be 1
            $result.Inactive | Should -BeFalse
            $result.LastActivityUtc | Should -Be $observedAt.ToString('o')
        }

        It 'throttles apply checks and supports disabling them with a zero interval' {
            Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 24 | Out-Null

            $throttled = @(Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 24)
            $disabled = @(Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 0)

            $throttled[0].RunStatus | Should -Be 'Throttled'
            $disabled[0].RunStatus | Should -Be 'Disabled'
        }

        It 'refuses to run an unlocked check when LOCALAPPDATA is missing or blank' -TestCases @(
            @{ Value = $null }
            @{ Value = '   ' }
        ) {
            param($Value)
            $env:LOCALAPPDATA = $Value
            Mock Invoke-PackageCacheHealthCheck { throw 'An unlocked check ran.' }

            { Test-DevDrivePackageCache } | Should -Throw '*LOCALAPPDATA*'
            { Test-DevDrivePackageCache -Quick -ApplyCheck } | Should -Throw '*LOCALAPPDATA*'
            $disabled = @(Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 0)
            $disabled[0].RunStatus | Should -Be 'Disabled'
            Should -Invoke Invoke-PackageCacheHealthCheck -Times 0 -Exactly
        }

        It 'skips an apply check and rejects an on-demand check when another check is running' {
            $path = Get-PackageCacheStatePath
            [void][IO.Directory]::CreateDirectory((Split-Path -Path $path -Parent))
            $lock = [IO.File]::Open("$path.lock", [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            try {
                $apply = @(Test-DevDrivePackageCache -Quick -ApplyCheck)
                $apply.Count | Should -Be 4
                @($apply | Where-Object { $_.RunStatus -eq 'Busy' }).Count | Should -Be 4
                { Test-DevDrivePackageCache } | Should -Throw '*another package-cache health check is already running*'
            }
            finally { $lock.Dispose() }
        }

        It 'warns but does not fail a chezmoi apply when another check is running' {
            $path = Get-PackageCacheStatePath
            [void][IO.Directory]::CreateDirectory((Split-Path -Path $path -Parent))
            $lock = [IO.File]::Open("$path.lock", [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $originalSource = $env:CHEZMOI_SOURCE_DIR
            $originalInterval = $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS
            $originalErrorAction = $ErrorActionPreference
            try {
                $env:CHEZMOI_SOURCE_DIR = Join-Path $script:HealthRepo 'home'
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = '24'
                $scriptPath = Join-Path $script:HealthRepo 'home\.chezmoiscripts\windows\run_always_36-check-package-caches.ps1'
                $warnings = @(. $scriptPath 3>&1 | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
                $warnings.Count | Should -Be 1
                "$($warnings[0])" | Should -Match 'another package-cache health check is already running'
            }
            finally {
                $lock.Dispose()
                $env:CHEZMOI_SOURCE_DIR = $originalSource
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = $originalInterval
                $ErrorActionPreference = $originalErrorAction
            }
        }

        It 'does not attribute a running full probe to an overlapping apply check' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'probe-entry'
            Set-Content -LiteralPath $file -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            $baseline = @(Test-DevDrivePackageCache -Quick)
            $ready = Join-Path $script:HealthTestRoot 'probe-ready'
            $release = Join-Path $script:HealthTestRoot 'probe-release'
            $public = (Join-Path $script:HealthRepo 'home\dot_config\powershell\modules\DotfilesHelpers\Public').Replace("'", "''")
            $root = $script:TestDriveRoot.Replace("'", "''")
            $quotedReady = $ready.Replace("'", "''")
            $quotedRelease = $release.Replace("'", "''")
            $childScript = @"
`$ErrorActionPreference = 'Stop'
. (Join-Path '$public' 'DevDrive.ps1')
. (Join-Path '$public' 'PackageCache.ps1')
. (Join-Path '$public' 'PackageCacheHealth.ps1')
function Get-DevDrivePath { @('$root') }
function Get-PackageCacheEnvironmentValue { param(`$Name) [Environment]::GetEnvironmentVariable(`$Name, 'Process') }
function Get-PackageCacheManagerExecutable { param(`$Manager) [pscustomobject]@{ Source = 'mock-manager.exe' } }
function Get-PackageCacheEffectivePath {
    param(`$Manager, `$Executable, `$WorkingDirectory)
    `$variable = switch (`$Manager) {
        'NuGet' { 'NUGET_PACKAGES' }
        'uv' { 'UV_CACHE_DIR' }
        'npm' { 'npm_config_cache' }
        'pip' { 'PIP_CACHE_DIR' }
    }
    [pscustomobject]@{ Path = [Environment]::GetEnvironmentVariable(`$variable, 'Process'); Status = 'Queried' }
}
function Invoke-PackageCacheFunctionalProbe {
    param(`$Manager, `$Executable, `$TargetPath, `$WorkingDirectory)
    if (`$Manager -eq 'NuGet') {
        Set-Content -LiteralPath (Join-Path `$TargetPath 'probe-entry') -Value 'probe-write'
        [IO.File]::WriteAllText('$quotedReady', 'ready')
        `$timer = [Diagnostics.Stopwatch]::StartNew()
        while (-not [IO.File]::Exists('$quotedRelease') -and `$timer.ElapsedMilliseconds -lt 20000) {
            Start-Sleep -Milliseconds 50
        }
        if (-not [IO.File]::Exists('$quotedRelease')) { throw 'Probe release timed out.' }
    }
    [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
}
Test-DevDrivePackageCache -BudgetMilliseconds 8000 -EntryLimit 100 | Out-Null
"@
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
            $shell = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
            $child = Start-Process -FilePath $shell -NoNewWindow -ArgumentList @('-NoProfile', '-NonInteractive',
                '-EncodedCommand', $encoded) -PassThru -RedirectStandardOutput (Join-Path $script:HealthTestRoot 'probe-run.out') `
                -RedirectStandardError (Join-Path $script:HealthTestRoot 'probe-run.err')
            # Windows PowerShell 5.1 needs the handle to retain the exit code.
            [void]$child.Handle
            try {
                $timer = [Diagnostics.Stopwatch]::StartNew()
                while (-not [IO.File]::Exists($ready) -and $timer.ElapsedMilliseconds -lt 15000) {
                    Start-Sleep -Milliseconds 50
                }
                [IO.File]::Exists($ready) | Should -BeTrue
                $apply = @(Test-DevDrivePackageCache -Quick -ApplyCheck)
                $apply[0].RunStatus | Should -Be 'Busy'
                [IO.File]::WriteAllText($release, 'continue')
                $child.WaitForExit(30000) | Should -BeTrue
                $child.ExitCode | Should -Be 0

                $after = @(Test-DevDrivePackageCache -Quick)
                $after[0].DriveLastActivityUtc | Should -Be $baseline[0].DriveLastActivityUtc
                $after[0].DriveProbeLastActivityUtc | Should -Not -BeNullOrEmpty
                $after[0].DriveActivityStatus | Should -Be 'InactiveProbeWritesObserved'
            }
            finally {
                if (-not $child.HasExited) { Stop-Process -Id $child.Id -Force }
            }
        }

        It 'preserves a newer apply timestamp when a stale check saves its state' {
            $path = Join-Path $env:LOCALAPPDATA 'dotfiles\package-cache-health.json'
            $newer = [datetime]::UtcNow
            $staleState = @{ Version = 1; LastQuickCheckUtc = $newer.AddHours(-2).ToString('o'); Caches = @{} }
            $newState = @{ Version = 1; LastQuickCheckUtc = $newer.ToString('o'); Caches = @{} }

            Write-PackageCacheState -Path $path -State $newState
            Write-PackageCacheState -Path $path -State $staleState

            $saved = Read-PackageCacheState -Path $path
            (ConvertTo-PackageCacheUtcDateTime $saved.LastQuickCheckUtc) | Should -Be $newer
        }

        It 'serializes state commits while retaining a concurrent apply timestamp' {
            $path = Join-Path $env:LOCALAPPDATA 'dotfiles\package-cache-health.json'
            $older = [datetime]::UtcNow.AddHours(-2).ToString('o')
            $newer = [datetime]::UtcNow.ToString('o')
            Write-PackageCacheState -Path $path -State @{ Version = 1; LastQuickCheckUtc = $older; Caches = @{} }
            $ready = Join-Path $script:HealthTestRoot 'state-writer-ready'
            $source = (Join-Path $script:HealthRepo 'home\dot_config\powershell\modules\DotfilesHelpers\Private\PackageCacheHealth.ps1').Replace("'", "''")
            $quotedPath = $path.Replace("'", "''")
            $quotedReady = $ready.Replace("'", "''")
            $childScript = @"
`$ErrorActionPreference = 'Stop'
. '$source'
`$state = @{ Version = 1; LastQuickCheckUtc = '$older'; Caches = @{} }
[IO.File]::WriteAllText('$quotedReady', 'ready')
Write-PackageCacheState -Path '$quotedPath' -State `$state
"@
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
            $lock = [IO.File]::Open("$path.lock", [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $child = $null
            try {
                $shell = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
                $child = Start-Process -FilePath $shell -NoNewWindow -ArgumentList @('-NoProfile', '-NonInteractive',
                    '-EncodedCommand', $encoded) -PassThru -RedirectStandardOutput (Join-Path $script:HealthTestRoot 'state-writer.out') `
                    -RedirectStandardError (Join-Path $script:HealthTestRoot 'state-writer.err')
                # Windows PowerShell 5.1 needs the handle to retain the exit code.
                [void]$child.Handle
                $timer = [Diagnostics.Stopwatch]::StartNew()
                while (-not [IO.File]::Exists($ready) -and $timer.ElapsedMilliseconds -lt 10000) {
                    Start-Sleep -Milliseconds 50
                }
                [IO.File]::Exists($ready) | Should -BeTrue
                Start-Sleep -Milliseconds 500
                $child.Refresh()
                $child.HasExited | Should -BeFalse
                $fresh = @{ Version = 1; LastQuickCheckUtc = $newer; Caches = @{} } | ConvertTo-Json -Depth 12
                [IO.File]::WriteAllText($path, $fresh)
                $lock.Dispose()
                $lock = $null
                $child.WaitForExit(10000) | Should -BeTrue
                $child.ExitCode | Should -Be 0

                $saved = Read-PackageCacheState -Path $path
                (ConvertTo-PackageCacheUtcDateTime $saved.LastQuickCheckUtc).ToString('o') | Should -Be $newer
            }
            finally {
                if ($lock) { $lock.Dispose() }
                if ($child -and -not $child.HasExited) { Stop-Process -Id $child.Id -Force }
            }
        }

        It 'returns completed diagnostics when the state file cannot be saved' {
            Mock Write-PackageCacheState { throw 'state directory is read-only' }

            $result = @(Test-DevDrivePackageCache -Quick -WarningAction SilentlyContinue)

            $result.Count | Should -Be 4
            $result[0].StateSaveStatus | Should -Be 'Failed'
            $result[0].StateSaveError | Should -Match 'state directory is read-only'
            $result[0].Messages -join ' ' | Should -Match 'state was not saved'
        }

        It 'reports observed recent writes without inferring inactivity from incomplete scans' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $files = 1..3 | ForEach-Object {
                $file = Join-Path $cache.TargetPath "file-$_.bin"
                Set-Content -LiteralPath $file -Value 'data'
                $file
            }

            $result = @(Test-DevDrivePackageCache -Quick -EntryLimit 1)
            $result[0].ScanStatus | Should -Be 'Incomplete'
            $result[0].DriveActivityStatus | Should -Be 'RecentWritesObservedIncompleteScan'

            foreach ($file in $files) {
                [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            }
            $result = @(Test-DevDrivePackageCache -Quick -EntryLimit 1)
            $result[0].DriveActivityStatus | Should -Be 'UnknownIncompleteScan'
        }

        It 'establishes a complete baseline after an incomplete first scan without reporting false growth' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            1..3 | ForEach-Object {
                Set-Content -LiteralPath (Join-Path $cache.TargetPath "file-$_.bin") -Value 'data'
            }
            $state = @{ Caches = @{} }
            $now = [datetime]::UtcNow

            $partial = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 1 -NowUtc $now -InactiveDays 30
            $baseline = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30
            $next = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30

            $partial.Complete | Should -BeFalse
            $baseline.Growth | Should -Be 'BaselineEstablished'
            $baseline.ChangedCount | Should -BeNullOrEmpty
            $next.HasBaseline | Should -BeTrue
            $next.ChangedCount | Should -Be 0
        }

        It 'uses newly discovered timestamps when a partial scan becomes complete' {
            $cache = $script:Definitions[0]
            $now = [datetime]::UtcNow
            $oldFile = [pscustomobject]@{ Length = 1; LastWriteUtc = $now.AddDays(-45).ToString('o') }
            $recentFile = [pscustomobject]@{ Length = 1; LastWriteUtc = $now.AddHours(-1).ToString('o') }
            $script:SnapshotQueue = [Collections.Queue]::new()
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ old = $oldFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $true; Files = @{ old = $oldFile; recent = $recentFile }
                    Errors = @(); EntryCount = 2
                })
            Mock Get-PackageCacheSnapshot { $script:SnapshotQueue.Dequeue() }
            $state = @{ Caches = @{} }

            Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30 | Out-Null
            $complete = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30

            $complete.Growth | Should -Be 'BaselineEstablished'
            $complete.ChangedCount | Should -BeNullOrEmpty
            $complete.Inactive | Should -BeFalse
            $complete.LastActivityUtc | Should -Be $recentFile.LastWriteUtc
        }

        It 'reports only overlapping file changes when a partial baseline becomes complete' {
            $cache = $script:Definitions[0]
            $now = [datetime]::UtcNow
            $oldFile = [pscustomobject]@{ Length = 1; LastWriteUtc = $now.AddDays(-45).ToString('o') }
            $changedFile = [pscustomobject]@{ Length = 2; LastWriteUtc = $oldFile.LastWriteUtc }
            $unseenFile = [pscustomobject]@{ Length = 1; LastWriteUtc = $oldFile.LastWriteUtc }
            $script:SnapshotQueue = [Collections.Queue]::new()
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ observed = $oldFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $true; Files = @{ observed = $changedFile; unseen = $unseenFile }
                    Errors = @(); EntryCount = 2
                })
            Mock Get-PackageCacheSnapshot { $script:SnapshotQueue.Dequeue() }
            $state = @{ Caches = @{} }

            Get-PackageCacheObservation -Key 'NuGet:C' -Path $cache.DefaultPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30 | Out-Null
            $complete = Get-PackageCacheObservation -Key 'NuGet:C' -Path $cache.DefaultPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30

            $complete.Growth | Should -Be 'BaselineEstablished'
            $complete.ChangedCount | Should -BeNullOrEmpty
            $complete.ObservedChangedCount | Should -Be 1
            $complete.ChangedPaths | Should -Contain 'observed'
            $complete.LastActivityUtc | Should -Be $now.ToString('o')
        }

        It 'does not repeatedly count a change observed by partial scans as new activity' {
            $cache = $script:Definitions[0]
            $start = [datetime]::UtcNow.AddDays(-45)
            $oldFile = [pscustomobject]@{ Length = 1; LastWriteUtc = $start.AddDays(-45).ToString('o') }
            $changedFile = [pscustomobject]@{ Length = 2; LastWriteUtc = $oldFile.LastWriteUtc }
            $script:SnapshotQueue = [Collections.Queue]::new()
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $true; Files = @{ a = $oldFile; b = $oldFile }; Errors = @(); EntryCount = 2
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ a = $changedFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ b = $oldFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ a = $changedFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $true; Files = @{ a = $changedFile; b = $oldFile }; Errors = @(); EntryCount = 2
                })
            Mock Get-PackageCacheSnapshot { $script:SnapshotQueue.Dequeue() }
            $state = @{ Caches = @{} }
            $params = @{
                Key = 'NuGet:D'; Path = $cache.TargetPath; State = $state
                Stopwatch = [Diagnostics.Stopwatch]::StartNew()
                BudgetMilliseconds = 1000; EntryLimit = 10; InactiveDays = 30
            }

            Get-PackageCacheObservation @params -NowUtc $start | Out-Null
            $first = Get-PackageCacheObservation @params -NowUtc $start.AddDays(1)
            Get-PackageCacheObservation @params -NowUtc $start.AddDays(40) | Out-Null
            $repeated = Get-PackageCacheObservation @params -NowUtc $start.AddDays(41)
            $complete = Get-PackageCacheObservation @params -NowUtc $start.AddDays(42)

            $first.ObservedChangedCount | Should -Be 1
            $repeated.ObservedChangedCount | Should -Be 0
            $complete.ChangedCount | Should -Be 0
            $complete.LastActivityUtc | Should -Be $start.AddDays(1).ToString('o')
            $complete.Inactive | Should -BeTrue
        }

        It 'keeps activity uncertain when partial observation history exceeds its budget' {
            $cache = $script:Definitions[0]
            $start = [datetime]::UtcNow.AddDays(-40)
            $oldFile = [pscustomobject]@{ Length = 1; LastWriteUtc = $start.AddDays(-45).ToString('o') }
            $script:SnapshotQueue = [Collections.Queue]::new()
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ a = $oldFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $false; Files = @{ b = $oldFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $true; Files = @{ b = $oldFile }; Errors = @(); EntryCount = 1
                })
            $script:SnapshotQueue.Enqueue([pscustomobject]@{
                    Exists = $true; Complete = $true; Files = @{ b = $oldFile }; Errors = @(); EntryCount = 1
                })
            Mock Get-PackageCacheSnapshot { $script:SnapshotQueue.Dequeue() }
            $state = @{ Caches = @{} }
            $params = @{
                Key = 'NuGet:D'; Path = $cache.TargetPath; State = $state
                Stopwatch = [Diagnostics.Stopwatch]::StartNew()
                BudgetMilliseconds = 1000; EntryLimit = 1; InactiveDays = 30
            }

            Get-PackageCacheObservation @params -NowUtc $start | Out-Null
            $overflow = Get-PackageCacheObservation @params -NowUtc $start.AddDays(1)
            $state.Caches['NuGet:D'].PartialFiles.Count | Should -Be 1
            $overflow.TrackingActivityUnknown | Should -BeTrue
            $rebaseline = Get-PackageCacheObservation @params -NowUtc $start.AddDays(2)
            $aged = Get-PackageCacheObservation @params -NowUtc $start.AddDays(35)

            $rebaseline.Growth | Should -Be 'BaselineEstablished'
            $rebaseline.TrackingActivityUnknown | Should -BeTrue
            $rebaseline.Inactive | Should -BeNullOrEmpty
            $aged.TrackingActivityUnknown | Should -BeFalse
            $aged.Inactive | Should -BeTrue
        }

        It 'does not attribute probe changes when the before-scan was incomplete' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'package.nupkg') -Value 'cached'
            $beforeIncomplete = [pscustomobject]@{ Complete = $false; Files = @{} }

            $result = Get-PackageCacheSnapshotAfterProbe -Path $cache.TargetPath `
                -BeforeSnapshot $beforeIncomplete -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10

            $result.Complete | Should -BeTrue
            $result.Comparable | Should -BeFalse
            $result.ChangedCount | Should -BeNullOrEmpty

            $beforeComplete = [pscustomobject]@{ Complete = $true; Files = @{} }
            $result = Get-PackageCacheSnapshotAfterProbe -Path $cache.TargetPath `
                -BeforeSnapshot $beforeComplete -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10
            $result.Comparable | Should -BeTrue
            $result.ChangedCount | Should -Be 1
        }

        It 'keeps activity uncertain after an incomplete probe until a safe baseline is restored' {
            $cache = $script:Definitions[0]
            foreach ($side in @('D', 'C')) {
                $path = if ($side -eq 'D') { $cache.TargetPath } else { $cache.DefaultPath }
                [void][IO.Directory]::CreateDirectory($path)
                $file = Join-Path $path "probe-$side.nupkg"
                Set-Content -LiteralPath $file -Value 'old'
                [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
                $state = @{ Caches = @{} }
                $key = "NuGet:$side"
                $before = Get-PackageCacheObservation -Key $key -Path $path `
                    -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                    -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30
                Update-PackageCacheProbeState -Entry $state.Caches[$key] `
                    -Snapshot ([pscustomobject]@{ Comparable = $false })
                Set-Content -LiteralPath $file -Value 'possible-probe-write'

                $rebaseline = Get-PackageCacheObservation -Key $key -Path $path `
                    -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                    -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30
                $unchanged = Get-PackageCacheObservation -Key $key -Path $path `
                    -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                    -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30

                $rebaseline.Growth | Should -Be 'BaselineEstablished'
                $rebaseline.ChangedCount | Should -BeNullOrEmpty
                $rebaseline.ActivityUnknown | Should -BeTrue
                $rebaseline.Inactive | Should -BeNullOrEmpty
                $unchanged.ActivityUnknown | Should -BeTrue
                $unchanged.LastActivityUtc | Should -Be $before.LastActivityUtc
                $unchanged.ChangedCount | Should -Be 0

                Set-Content -LiteralPath (Join-Path $path 'organic-write.nupkg') -Value 'organic'
                $organic = Get-PackageCacheObservation -Key $key -Path $path `
                    -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                    -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30
                $organic.Growth | Should -Be 'ChangedSinceLastCheck'
                $organic.Inactive | Should -BeFalse
            }
        }

        It 'tracks probe writes separately from organic cache activity' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'package.nupkg'
            Set-Content -LiteralPath $file -Value 'cached'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            $state = @{ Caches = @{} }
            $now = [datetime]::UtcNow
            $before = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc $now -InactiveDays 30
            $beforeProbe = Get-PackageCacheSnapshot -Path $cache.TargetPath `
                -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) -BudgetMilliseconds 1000 -EntryLimit 10

            Set-Content -LiteralPath $file -Value 'probe-write'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow)
            $after = Get-PackageCacheSnapshotAfterProbe -Path $cache.TargetPath -BeforeSnapshot $beforeProbe `
                -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10
            Update-PackageCacheProbeState -Entry $state.Caches['NuGet:D'] -Snapshot $after

            $next = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30

            $before.Inactive | Should -BeTrue
            $next.Inactive | Should -BeTrue
            $next.LastActivityUtc | Should -Be $before.LastActivityUtc
            $state.Caches['NuGet:D'].ProbeLastActivityUtc | Should -Not -BeNullOrEmpty

            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'unrelated-organic-write.nupkg') -Value 'organic'
            $afterOrganicWrite = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30

            $afterOrganicWrite.Growth | Should -Be 'ChangedSinceLastCheck'
            $afterOrganicWrite.LastActivityUtc | Should -Not -Be $before.LastActivityUtc
        }

        It 'retains a change made before the probe even when the probe changes the same file' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'package.nupkg'
            Set-Content -LiteralPath $file -Value 'old'
            $state = @{ Caches = @{} }
            Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30 | Out-Null
            Set-Content -LiteralPath $file -Value 'organic-before-probe'
            $beforeProbe = Get-PackageCacheSnapshot -Path $cache.TargetPath `
                -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) -BudgetMilliseconds 1000 -EntryLimit 10
            Set-Content -LiteralPath $file -Value 'probe-change-after-organic'
            $afterProbe = Get-PackageCacheSnapshotAfterProbe -Path $cache.TargetPath -BeforeSnapshot $beforeProbe `
                -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) -BudgetMilliseconds 1000 -EntryLimit 10
            Update-PackageCacheProbeState -Entry $state.Caches['NuGet:D'] -Snapshot $afterProbe

            $next = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30
            $next.Growth | Should -Be 'ChangedSinceLastCheck'
            $next.ChangedCount | Should -Be 1
        }

        It 'reports recent probe writes without marking an otherwise inactive cache active' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'stale-package.nupkg'
            Set-Content -LiteralPath $file -Value 'cached'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                if ($Manager -eq 'NuGet') {
                    $probeFile = Join-Path $TargetPath 'stale-package.nupkg'
                    Set-Content -LiteralPath $probeFile -Value 'probe-write'
                    [IO.File]::SetLastWriteTimeUtc($probeFile, [datetime]::UtcNow)
                }
                [pscustomobject]@{
                    Status = 'Passed'
                    CommandStatus = 'Passed'
                    CacheEvidenceStatus = 'Verified'
                    Detail = ''
                }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].DriveActivityStatus | Should -Be 'InactiveProbeWritesObserved'
            (ConvertTo-PackageCacheUtcDateTime $result[0].DriveLastActivityUtc) |
                Should -BeLessThan ([datetime]::UtcNow.AddDays(-30))
            $result[0].DriveProbeLastActivityUtc | Should -Not -BeNullOrEmpty
            $result[0].ProbeDCacheWrites | Should -Be 1
        }

        It 'does not recommend cleanup when a probe snapshot is incomplete' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'stale-package.nupkg'
            Set-Content -LiteralPath $file -Value 'cached'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }
            Mock Get-PackageCacheSnapshotAfterProbe {
                [pscustomobject]@{
                    Complete = $false; Comparable = $false; ChangedCount = $null
                    ChangedPaths = @(); AllChangedPaths = @(); ChangedAtUtc = $null; Files = @{}
                }
            }

            $result = @(Test-DevDrivePackageCache)
            $next = @(Test-DevDrivePackageCache -Quick)

            $result[0].DriveActivityStatus | Should -Be 'UnknownProbeWindow'
            $result[0].Messages -join ' ' | Should -Not -Match 'review for cleanup'
            $next[0].DriveActivityStatus | Should -Be 'UnknownProbeWindow'
        }

        It 'reports an unknown probe window for a newly observed empty cache' {
            [void][IO.Directory]::CreateDirectory($script:Definitions[0].TargetPath)
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }
            Mock Get-PackageCacheSnapshotAfterProbe {
                [pscustomobject]@{
                    Complete = $false; Comparable = $false; ChangedCount = $null
                    ChangedPaths = @(); AllChangedPaths = @(); ChangedAtUtc = $null; Files = @{}
                }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].DriveActivityStatus | Should -Be 'UnknownProbeWindow'
            $result[0].Messages -join ' ' | Should -Match 'Activity is uncertain'
        }

        It 'saves completed probe observations and marks a failed probe window unknown' {
            $npm = $script:Definitions[2]
            [void][IO.Directory]::CreateDirectory($npm.TargetPath)
            $npmFile = Join-Path $npm.TargetPath 'existing-entry'
            Set-Content -LiteralPath $npmFile -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($npmFile, [datetime]::UtcNow.AddDays(-45))
            $before = @(Test-DevDrivePackageCache -Quick)
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                if ($Manager -eq 'npm') {
                    Set-Content -LiteralPath (Join-Path $TargetPath 'existing-entry') -Value 'probe-write'
                }
                if ($Manager -eq 'pip') {
                    [void][IO.Directory]::CreateDirectory($TargetPath)
                    Set-Content -LiteralPath (Join-Path $TargetPath 'uncertain-entry') -Value 'probe-write'
                    throw 'Could not stop the probe process tree.'
                }
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }

            { Test-DevDrivePackageCache } | Should -Throw '*Could not stop the probe process tree*'

            $state = Read-PackageCacheState -Path (Get-PackageCacheStatePath)
            $state.Caches['npm:D'].ProbeLastActivityUtc | Should -Not -BeNullOrEmpty
            $state.Caches['pip:D'].UnknownProbeActivityUtc | Should -Not -BeNullOrEmpty
            $after = @(Test-DevDrivePackageCache -Quick)
            $after[2].DriveLastActivityUtc | Should -Be $before[2].DriveLastActivityUtc
            $after[3].DriveActivityStatus | Should -Be 'UnknownProbeWindow'
        }

        It 'does not attribute another manager probe write to the next manager' {
            $npmCache = $script:Definitions[2]
            [void][IO.Directory]::CreateDirectory($npmCache.DefaultPath)
            $oldFile = Join-Path $npmCache.DefaultPath 'old-npm-entry'
            Set-Content -LiteralPath $oldFile -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($oldFile, [datetime]::UtcNow.AddDays(-45))
            $script:OldNpmFileForProbeTest = $oldFile
            Test-DevDrivePackageCache -Quick | Out-Null
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                if ($Manager -eq 'NuGet') {
                    Set-Content -LiteralPath $script:OldNpmFileForProbeTest -Value 'changed during the NuGet probe'
                    [IO.File]::SetLastWriteTimeUtc($script:OldNpmFileForProbeTest, [datetime]::UtcNow)
                }
                [pscustomobject]@{
                    Status = 'Passed'
                    CommandStatus = 'Passed'
                    CacheEvidenceStatus = 'Verified'
                    Detail = ''
                }
            }

            $result = @(Test-DevDrivePackageCache)
            $nextQuickCheck = @(Test-DevDrivePackageCache -Quick)

            $result[2].ProbeOldCacheWrites | Should -Be 0
            $nextQuickCheck[2].OldCacheStatus | Should -Be 'ChangedSinceLastCheck'
        }

        It 'does not attribute effective query writes to organic activity when queries fail or succeed' {
            $cache = $script:Definitions[0]
            foreach ($path in @($cache.TargetPath, $cache.DefaultPath)) {
                [void][IO.Directory]::CreateDirectory($path)
                $file = Join-Path $path 'query-entry'
                Set-Content -LiteralPath $file -Value 'old'
                [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            }
            $baseline = @(Test-DevDrivePackageCache -Quick)
            $script:QueryFails = $true
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                if ($Manager -eq 'NuGet') {
                    foreach ($path in @($script:Definitions[0].TargetPath, $script:Definitions[0].DefaultPath)) {
                        Set-Content -LiteralPath (Join-Path $path 'query-entry') -Value "query-$script:QueryFails"
                    }
                    if ($script:QueryFails) {
                        return [pscustomobject]@{ Path = $null; Status = 'QueryFailed'; Detail = 'query failed' }
                    }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }

            $failed = @(Test-DevDrivePackageCache)
            $afterFailure = @(Test-DevDrivePackageCache -Quick)
            $failed[0].EffectiveConfigStatus | Should -Be 'QueryFailed'
            $failed[0].ProbeStatus | Should -Be 'NotRun'
            $failed[0].ProbeDCacheWrites | Should -Be 1
            $afterFailure[0].DriveLastActivityUtc | Should -Be $baseline[0].DriveLastActivityUtc
            $afterFailure[0].OldCacheStatus | Should -Be 'NoChangeObserved'

            $script:QueryFails = $false
            $succeeded = @(Test-DevDrivePackageCache)
            $afterSuccess = @(Test-DevDrivePackageCache -Quick)
            $succeeded[0].ProbeStatus | Should -Be 'Passed'
            $succeeded[0].ProbeDCacheWrites | Should -Be 1
            $afterSuccess[0].DriveLastActivityUtc | Should -Be $baseline[0].DriveLastActivityUtc
            $afterSuccess[0].OldCacheStatus | Should -Be 'NoChangeObserved'
        }

        It 'saves completed probes and marks the window unknown when an effective query throws' {
            $npm = $script:Definitions[2]
            $pip = $script:Definitions[3]
            foreach ($cache in @($npm, $pip)) {
                [void][IO.Directory]::CreateDirectory($cache.TargetPath)
                $file = Join-Path $cache.TargetPath 'existing-entry'
                Set-Content -LiteralPath $file -Value 'old'
                [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            }
            $before = @(Test-DevDrivePackageCache -Quick)
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                if ($Manager -eq 'pip') {
                    Set-Content -LiteralPath (Join-Path $script:Definitions[3].TargetPath 'existing-entry') -Value 'query-write'
                    throw 'Could not stop the query process tree.'
                }
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                if ($Manager -eq 'npm') {
                    Set-Content -LiteralPath (Join-Path $TargetPath 'existing-entry') -Value 'probe-write'
                }
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }

            { Test-DevDrivePackageCache } | Should -Throw '*Could not stop the query process tree*'

            $state = Read-PackageCacheState -Path (Get-PackageCacheStatePath)
            $state.Caches['npm:D'].ProbeLastActivityUtc | Should -Not -BeNullOrEmpty
            $state.Caches['pip:D'].UnknownProbeActivityUtc | Should -Not -BeNullOrEmpty
            $after = @(Test-DevDrivePackageCache -Quick)
            $after[2].DriveLastActivityUtc | Should -Be $before[2].DriveLastActivityUtc
            $after[3].DriveActivityStatus | Should -Be 'UnknownProbeWindow'
        }

        It 'does not trust or probe a cache beneath a redirected ancestor' -Skip:($env:OS -ne 'Windows_NT') {
            $redirect = Join-Path $script:HealthTestRoot 'redirected-cache'
            [void][IO.Directory]::CreateDirectory((Join-Path $redirect 'nuget'))
            Set-Content -LiteralPath (Join-Path $redirect 'nuget\entry') -Value 'outside the Dev Drive'
            [void][IO.Directory]::CreateDirectory((Split-Path -Path $script:CacheRoot -Parent))
            $junction = Invoke-PackageCacheProcess -FilePath $env:ComSpec `
                -Arguments @('/d', '/c', 'mklink', '/J', $script:CacheRoot, $redirect) `
                -WorkingDirectory $script:HealthTestRoot -TimeoutSeconds 10
            $junction.ExitCode | Should -Be 0
            ([IO.File]::GetAttributes($script:CacheRoot) -band [IO.FileAttributes]::ReparsePoint) |
                Should -Not -Be 0
            ([IO.File]::GetAttributes($script:Definitions[0].TargetPath) -band [IO.FileAttributes]::ReparsePoint) |
                Should -Be 0
            Mock Get-Item {
                [IO.DirectoryInfo]::new($LiteralPath)
            }
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                [pscustomobject]@{ Path = $script:Definitions[0].TargetPath; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }

            $quick = @(Test-DevDrivePackageCache -Quick)
            $full = @(Test-DevDrivePackageCache)

            $quick[0].ScanStatus | Should -Be 'Incomplete'
            $quick[0].DriveActivityStatus | Should -Be 'UnknownIncompleteScan'
            $quick[0].ScanErrors -join ' ' | Should -Match 'reparse point'
            $full[0].EffectiveConfigStatus | Should -Be 'UnsafePath'
            $full[0].ProbeStatus | Should -Be 'NotRunUnsafePath'
            Should -Invoke Get-PackageCacheEffectivePath -Times 0 -Exactly
            Should -Invoke Invoke-PackageCacheFunctionalProbe -Times 0 -Exactly

            [IO.Directory]::Delete($script:CacheRoot)
            [void][IO.Directory]::CreateDirectory($script:Definitions[0].TargetPath)
            $file = Join-Path $script:Definitions[0].TargetPath 'old-entry'
            Set-Content -LiteralPath $file -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            $after = @(Test-DevDrivePackageCache -Quick)
            $after[0].DriveActivityStatus | Should -Be 'UnknownTrackingWindow'
        }

        It 'does not probe a cache containing a discovered reparse point' -Skip:($env:OS -ne 'Windows_NT') {
            $cache = $script:Definitions[0]
            $redirect = Join-Path $script:HealthTestRoot 'redirected-entry'
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            [void][IO.Directory]::CreateDirectory($redirect)
            $junction = Invoke-PackageCacheProcess -FilePath $env:ComSpec `
                -Arguments @('/d', '/c', 'mklink', '/J', (Join-Path $cache.TargetPath 'linked'), $redirect) `
                -WorkingDirectory $script:HealthTestRoot -TimeoutSeconds 10
            $junction.ExitCode | Should -Be 0
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].EffectiveConfigStatus | Should -Be 'UnsafePath'
            $result[0].ProbeStatus | Should -Be 'NotRunUnsafePath'
            $result[0].DriveActivityStatus | Should -Be 'UnknownIncompleteScan'
            $result[0].ScanErrors -join ' ' | Should -Match 'Skipped reparse point'
            Should -Invoke Get-PackageCacheEffectivePath -Times 0 -Exactly -ParameterFilter { $Manager -eq 'NuGet' }
        }

        It 'does not trust a cache that becomes unsafe during the query/probe window' -TestCases @(
            @{ UnsafeOn = 2; ExpectedProbe = 'NotRunUnsafePath'; ExpectedEvidence = 'NotChecked' }
            @{ UnsafeOn = 3; ExpectedProbe = 'UnsafePath'; ExpectedEvidence = 'Unverified' }
        ) {
            param($UnsafeOn, $ExpectedProbe, $ExpectedEvidence)

            $script:DriveSnapshotCount = 0
            $script:UnsafeSnapshotNumber = $UnsafeOn
            Mock Get-PackageCacheSnapshot {
                [pscustomobject]@{
                    Exists = $false; Complete = $true; PathUnsafe = $false
                    Files = @{}; Errors = @(); EntryCount = 0
                }
            }
            Mock Get-PackageCacheSnapshot {
                $script:DriveSnapshotCount++
                if ($script:DriveSnapshotCount -eq $script:UnsafeSnapshotNumber) {
                    return [pscustomobject]@{
                        Exists = $true; Complete = $false; PathUnsafe = $true
                        Files = @{}; Errors = @('Cache root is a reparse point'); EntryCount = 0
                    }
                }
                [pscustomobject]@{
                    Exists = $true; Complete = $true; PathUnsafe = $false
                    Files = @{}; Errors = @(); EntryCount = 0
                }
            } -ParameterFilter { $Path -eq $script:Definitions[0].TargetPath }
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                [pscustomobject]@{ Path = $script:ExpectedPaths[$variable]; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{ Status = 'Passed'; CommandStatus = 'Passed'; CacheEvidenceStatus = 'Verified' }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].EffectiveConfigStatus | Should -Be 'UnsafePath'
            $result[0].ProbeStatus | Should -Be $ExpectedProbe
            $result[0].ProbeCacheEvidenceStatus | Should -Be $ExpectedEvidence
            $result[0].DriveActivityStatus | Should -Be 'UnknownIncompleteScan'
            $result[0].ScanStatus | Should -Be 'Incomplete'
            $result[0].ScanErrors -join ' ' | Should -Match 'reparse point'
            $state = Read-PackageCacheState -Path (Get-PackageCacheStatePath)
            $state.Caches['NuGet:D'].UnknownTrackingActivityUtc | Should -Not -BeNullOrEmpty
        }

        It 'runs full probes only when effective manager paths match the Dev Drive' {
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Get-PackageCacheEffectivePath {
                $variable = switch ($Manager) {
                    'NuGet' { 'NUGET_PACKAGES' }
                    'uv' { 'UV_CACHE_DIR' }
                    'npm' { 'npm_config_cache' }
                    'pip' { 'PIP_CACHE_DIR' }
                }
                $path = if ($Manager -eq 'NuGet') { 'C:\wrong-cache' } else { $script:ExpectedPaths[$variable] }
                [pscustomobject]@{ Path = $path; Status = 'Queried'; Detail = $null }
            }
            Mock Invoke-PackageCacheFunctionalProbe {
                [pscustomobject]@{
                    Status = 'Passed'
                    CommandStatus = 'Passed'
                    CacheEvidenceStatus = 'Verified'
                    Detail = ''
                }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].EffectiveConfigStatus | Should -Be 'Mismatch'
            $result[0].ProbeStatus | Should -Be 'NotRunMismatch'
            Should -Invoke Invoke-PackageCacheFunctionalProbe -Times 3 -Exactly
        }

        It 'detects an evaluated NuGet restore override relative to the project' {
            $projectDirectory = Join-Path $script:TestDriveRoot 'project'
            [void][IO.Directory]::CreateDirectory($projectDirectory)
            $project = New-PackageCacheNuGetProbeProject -Directory $projectDirectory
            Mock Invoke-PackageCacheProcess {
                $output = if ($Arguments[0] -eq 'nuget') {
                    "global-packages: $($script:ExpectedPaths['NUGET_PACKAGES'])"
                }
                else { 'relative-cache' }
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $output; Error = '' }
            }

            $result = Get-PackageCacheEffectivePath -Manager NuGet -Executable 'dotnet.exe' `
                -WorkingDirectory $script:TestDriveRoot -NuGetProjectPath $project

            $result.Status | Should -Be 'Queried'
            $result.Path | Should -Be ([IO.Path]::GetFullPath((Join-Path $projectDirectory 'relative-cache')))
        }

        It 'marks the NuGet query window unknown when MSBuild termination is unconfirmed on call <FailedInvocation>' -TestCases @(
            @{ FailedInvocation = 1 }
            @{ FailedInvocation = 2 }
        ) {
            param($FailedInvocation)
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'existing-entry'
            Set-Content -LiteralPath $file -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))
            Test-DevDrivePackageCache -Quick | Out-Null
            $script:FailedMSBuildInvocation = $FailedInvocation
            $script:MSBuildInvocationCount = 0
            Mock Get-PackageCacheManagerExecutable { [pscustomobject]@{ Source = 'mock-manager.exe' } }
            Mock Invoke-PackageCacheProcess {
                if ($Arguments[0] -eq 'msbuild') {
                    $script:MSBuildInvocationCount++
                    if ($script:MSBuildInvocationCount -eq $script:FailedMSBuildInvocation) {
                        Set-Content -LiteralPath (Join-Path $script:Definitions[0].TargetPath 'existing-entry') -Value 'query-write'
                        throw 'Process output streams timed out and its process tree could not be stopped.'
                    }
                    return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = ''; Error = '' }
                }
                [pscustomobject]@{
                    ExitCode = 0; TimedOut = $false
                    Output = "global-packages: $($script:ExpectedPaths['NUGET_PACKAGES'])"; Error = ''
                }
            }

            Push-Location $script:TestDriveRoot
            try {
                { Test-DevDrivePackageCache } | Should -Throw '*process tree could not be stopped*'
            }
            finally { Pop-Location }

            $state = Read-PackageCacheState -Path (Get-PackageCacheStatePath)
            $state.Caches['NuGet:D'].UnknownProbeActivityUtc | Should -Not -BeNullOrEmpty
            $after = @(Test-DevDrivePackageCache -Quick)
            $after[0].DriveActivityStatus | Should -Be 'UnknownProbeWindow'
            @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                Should -Be 0
            Should -Invoke Invoke-PackageCacheProcess -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'restore' }
        }

        It 'reports a structured NuGet evaluation <ExpectedStatus> without throwing' -TestCases @(
            @{ TimedOut = $true; ExitCode = -1; ExpectedStatus = 'TimedOut' }
            @{ TimedOut = $false; ExitCode = 1; ExpectedStatus = 'QueryFailed' }
        ) {
            param($TimedOut, $ExitCode, $ExpectedStatus)
            $script:EvaluationTimedOut = $TimedOut
            $script:EvaluationExitCode = $ExitCode
            Mock Invoke-PackageCacheProcess {
                if ($Arguments[0] -eq 'msbuild') {
                    return [pscustomobject]@{
                        ExitCode = $script:EvaluationExitCode; TimedOut = $script:EvaluationTimedOut
                        Output = ''; Error = 'evaluation did not succeed'
                    }
                }
                [pscustomobject]@{
                    ExitCode = 0; TimedOut = $false
                    Output = "global-packages: $($script:ExpectedPaths['NUGET_PACKAGES'])"; Error = ''
                }
            }

            $result = Get-PackageCacheEffectivePath -Manager NuGet -Executable 'dotnet.exe' `
                -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be $ExpectedStatus
            $result.Detail | Should -Be 'evaluation did not succeed'
            @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                Should -Be 0
        }

        It 'reports NuGet query workspace setup failures without running MSBuild' {
            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{
                    ExitCode = 0; TimedOut = $false
                    Output = "global-packages: $($script:ExpectedPaths['NUGET_PACKAGES'])"; Error = ''
                }
            }
            Mock New-PackageCacheNuGetProbeProject { throw 'Cannot create probe project.' }

            $result = Get-PackageCacheEffectivePath -Manager NuGet -Executable 'dotnet.exe' `
                -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be 'QueryFailed'
            $result.Detail | Should -Match 'Cannot create probe project'
            @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                Should -Be 0
            Should -Invoke Invoke-PackageCacheProcess -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'msbuild' }
        }

        It 'detects an inherited NuGet restore override using the installed SDK' {
            $dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if (-not $dotnet) {
                Set-ItResult -Skipped -Because 'The .NET SDK is not installed.'
                return
            }
            $sdk = Invoke-PackageCacheProcess -FilePath $dotnet.Source -Arguments @('--version') `
                -WorkingDirectory $script:TestDriveRoot -TimeoutSeconds 10
            if ($sdk.TimedOut) { throw 'Timed out checking the selected .NET SDK.' }
            if ($sdk.ExitCode -ne 0) {
                Set-ItResult -Skipped -Because 'No .NET SDK is selected for the test directory.'
                return
            }
            if ($sdk.Output -notmatch '^(\d+)\.') { throw "Unrecognized .NET SDK version: $($sdk.Output)" }
            if ([int]$Matches[1] -lt 8) {
                Set-ItResult -Skipped -Because 'MSBuild -getProperty requires .NET SDK 8 or later.'
                return
            }
            @'
<Project>
  <PropertyGroup>
    <RestorePackagesPath>$(MSBuildThisFileDirectory)different-cache</RestorePackagesPath>
  </PropertyGroup>
</Project>
'@ | Set-Content -LiteralPath (Join-Path $script:TestDriveRoot 'Directory.Build.props') -Encoding UTF8
            $expected = Join-Path $script:TestDriveRoot 'different-cache'

            $result = Get-PackageCacheEffectivePath -Manager NuGet -Executable $dotnet.Source `
                -WorkingDirectory $script:TestDriveRoot
            $probe = Invoke-PackageCacheFunctionalProbe -Manager NuGet -Executable $dotnet.Source `
                -TargetPath $script:ExpectedPaths['NUGET_PACKAGES'] -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be 'Queried'
            $result.Path | Should -Be $expected
            $probe.Status | Should -Be 'NotRunMismatch'
            [IO.Directory]::Exists($expected) | Should -BeFalse
        }

        It 'does not run a NuGet restore when project settings redirect it away from the target' {
            $cache = $script:Definitions[0]
            $script:UnexpectedRestorePath = Join-Path $script:TestDriveRoot 'wrong-cache'
            Mock Invoke-PackageCacheProcess {
                $output = if ($Arguments[0] -eq 'nuget') {
                    "global-packages: $($script:ExpectedPaths['NUGET_PACKAGES'])"
                }
                elseif ($Arguments[0] -eq 'msbuild') { $script:UnexpectedRestorePath }
                else { throw 'Restore must not run with a mismatched cache path.' }
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $output; Error = '' }
            }

            $result = Invoke-PackageCacheFunctionalProbe -Manager NuGet -Executable 'dotnet.exe' `
                -TargetPath $cache.TargetPath -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be 'NotRunMismatch'
            $result.EffectiveConfigStatus | Should -Be 'Mismatch'
            $result.EffectivePath | Should -Be $script:UnexpectedRestorePath
            Should -Invoke Invoke-PackageCacheProcess -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'restore' }
        }

        It 'restores without forcing the cache path and opts out of central package versions' {
            $cache = $script:Definitions[0]
            $packageDirectory = Join-Path $cache.TargetPath 'newtonsoft.json\13.0.3'
            [void][IO.Directory]::CreateDirectory($packageDirectory)
            Set-Content -LiteralPath (Join-Path $packageDirectory 'newtonsoft.json.13.0.3.nupkg') -Value 'cached'
            $script:RestoreArguments = @()
            $script:RestoreProject = ''
            Mock Invoke-PackageCacheProcess {
                if ($Arguments[0] -eq 'nuget') {
                    $output = "global-packages: $($script:ExpectedPaths['NUGET_PACKAGES'])"
                }
                elseif ($Arguments[0] -eq 'msbuild') { $output = '' }
                else {
                    $script:RestoreArguments = @($Arguments)
                    $script:RestoreProject = Get-Content -LiteralPath $Arguments[1] -Raw
                    $output = 'restored'
                }
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $output; Error = '' }
            }

            $result = Invoke-PackageCacheFunctionalProbe -Manager NuGet -Executable 'dotnet.exe' `
                -TargetPath $cache.TargetPath -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be 'Passed'
            $script:RestoreArguments | Should -Not -Contain '--packages'
            $script:RestoreProject | Should -Match '<ManagePackageVersionsCentrally>false</ManagePackageVersionsCentrally>'
        }

        It 'reports an unavailable manager instead of treating it as healthy' {
            Mock Get-PackageCacheManagerExecutable { $null }

            $result = @(Test-DevDrivePackageCache)

            $result[0].EffectiveConfigStatus | Should -Be 'Unavailable'
            $result[0].ProbeStatus | Should -Be 'Unavailable'
        }

        It 'reports functional probe failures and timeouts' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'package.nupkg') -Value 'cached'

            Mock Invoke-PackageCacheProcess {
                $output = if ($Arguments -contains 'ls') {
                    'make-fetch-happen:request-cache:https://registry.npmjs.org/is-number'
                }
                else { '7.0.0' }
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $output; Error = '' }
            }
            $passed = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' -TargetPath $cache.TargetPath
            $passed.Status | Should -Be 'Passed'
            $passed.CommandStatus | Should -Be 'Passed'
            $passed.CacheEvidenceStatus | Should -Be 'Verified'

            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = 'unrelated-cache-entry'; Error = '' }
            }
            $unverified = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' -TargetPath $cache.TargetPath
            $unverified.Status | Should -Be 'CacheUnverified'
            $unverified.CommandStatus | Should -Be 'Passed'
            $unverified.CacheEvidenceStatus | Should -Be 'Unverified'

            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{ ExitCode = 1; TimedOut = $false; Output = ''; Error = 'offline' }
            }
            $failed = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' -TargetPath $cache.TargetPath
            $failed.Status | Should -Be 'Failed'

            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{ ExitCode = -1; TimedOut = $true; Output = ''; Error = 'timed out' }
            }
            $timedOut = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' -TargetPath $cache.TargetPath
            $timedOut.Status | Should -Be 'TimedOut'
        }

        It 'verifies npm cache evidence from a custom registry' {
            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{
                    ExitCode = 0
                    TimedOut = $false
                    Output = 'make-fetch-happen:request-cache:https://example.invalid/is-number'
                    Error = ''
                }
            }

            $evidence = Get-PackageCacheProbeEvidence -Manager npm -Executable 'npm' `
                -TargetPath $script:Definitions[0].TargetPath -WorkingDirectory $script:TestDriveRoot

            $evidence.Exists | Should -BeTrue
        }

        It 'requires a cached pip wheel rather than only cached metadata' {
            $script:PipEvidenceOutput = @'
Using cached packaging-24.2-py3-none-any.whl.metadata (3.2 kB)
Downloading packaging-24.2-py3-none-any.whl (65 kB)
'@
            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $script:PipEvidenceOutput; Error = '' }
            }
            $parameters = @{
                Manager = 'pip'; Executable = 'python'; TargetPath = $script:Definitions[3].TargetPath
                WorkingDirectory = $script:TestDriveRoot; TemporaryDirectory = $script:HealthTestRoot
            }

            (Get-PackageCacheProbeEvidence @parameters).Exists | Should -BeFalse
            $script:PipEvidenceOutput = 'Using cached packaging-24.2-py3-none-any.whl (65 kB)'
            (Get-PackageCacheProbeEvidence @parameters).Exists | Should -BeTrue
        }

        It 'runs the functional probe from the caller directory and removes its workspace' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'package.nupkg') -Value 'cached'
            $script:ProbeWorkingDirectory = $null
            Mock Invoke-PackageCacheProcess {
                $script:ProbeWorkingDirectory = $WorkingDirectory
                @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                    Should -Be 1
                $output = if ($Arguments -contains 'ls') {
                    'make-fetch-happen:request-cache:https://registry.npmjs.org/is-number'
                }
                else { '7.0.0' }
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = $output; Error = '' }
            }

            $result = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' `
                -TargetPath $cache.TargetPath -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be 'Passed'
            $script:ProbeWorkingDirectory | Should -Be $script:TestDriveRoot
            @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                Should -Be 0
        }

        It 'removes long probe paths without following junctions' -Skip:($env:OS -ne 'Windows_NT') {
            $working = Join-Path $script:HealthTestRoot ('working-' + ('x' * 75))
            $outside = Join-Path $script:HealthTestRoot 'outside-probe'
            [void][IO.Directory]::CreateDirectory($working)
            [void][IO.Directory]::CreateDirectory($outside)
            $sentinel = Join-Path $outside 'sentinel.txt'
            [IO.File]::WriteAllText($sentinel, 'preserve')
            $script:GeneratedWorkspace = $null
            $script:OutsideProbe = $outside
            $script:LongProbeFileLength = 0
            Mock Invoke-PackageCacheProcess {
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '7.0.0'; Error = '' }
            }
            Mock Get-PackageCacheProbeEvidence {
                $script:GeneratedWorkspace = $TemporaryDirectory
                $nested = Join-Path $TemporaryDirectory ('nested-' + ('y' * 75))
                [void][IO.Directory]::CreateDirectory("\\?\$nested")
                $file = Join-Path $nested 'readonly.txt'
                $script:LongProbeFileLength = $file.Length
                [IO.File]::WriteAllText("\\?\$file", 'temporary')
                [IO.File]::SetAttributes("\\?\$file", [IO.FileAttributes]::ReadOnly)
                & $env:ComSpec /d /c mklink /J (Join-Path $TemporaryDirectory 'linked') $script:OutsideProbe | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'Could not create the probe junction.' }
                [pscustomobject]@{ Exists = $true; Detail = $null }
            }

            try {
                $output = @(Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' `
                        -TargetPath $script:Definitions[2].TargetPath -WorkingDirectory $working 3>&1)
                $warnings = @($output | Where-Object { $_ -is [Management.Automation.WarningRecord] })
                $result = @($output | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })[0]

                $result.Status | Should -Be 'Passed'
                $script:LongProbeFileLength | Should -BeGreaterThan 260
                $warnings.Count | Should -Be 0
                [IO.Directory]::Exists($script:GeneratedWorkspace) | Should -BeFalse
                [IO.File]::Exists($sentinel) | Should -BeTrue
            }
            finally {
                if ($script:GeneratedWorkspace -and [IO.Directory]::Exists($script:GeneratedWorkspace)) {
                    Remove-Item -LiteralPath "\\?\$($script:GeneratedWorkspace)" -Recurse -Force -ErrorAction Stop
                }
            }
        }

        It 'terminates child processes when a package-manager command times out' {
            $childPidPath = Join-Path $script:HealthTestRoot 'child-process-id.txt'
            $quotedChildPidPath = $childPidPath.Replace("'", "''")
            $command = "@echo off`r`npowershell.exe -NoProfile -Command `"`$PID | Set-Content -LiteralPath '$quotedChildPidPath'; Start-Sleep -Seconds 30`"`r`n"
            $scriptPath = Join-Path $script:HealthTestRoot 'wait-for-child.cmd'
            Set-Content -LiteralPath $scriptPath -Value $command -Encoding ASCII

            $result = Invoke-PackageCacheProcess -FilePath $scriptPath -Arguments @() `
                -WorkingDirectory $script:HealthTestRoot -TimeoutSeconds 6

            $result.TimedOut | Should -BeTrue
            $childPidPath | Should -Exist
            $childPid = [int](Get-Content -LiteralPath $childPidPath -Raw)
            Get-Process -Id $childPid -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }

        It 'bounds output reads when an exited command leaves a child holding the pipes' {
            $childPidPath = Join-Path $script:HealthTestRoot 'pipe-child-process-id.txt'
            $parentExitPath = Join-Path $script:HealthTestRoot 'pipe-parent-exiting.txt'
            $quotedChildPidPath = $childPidPath.Replace("'", "''")
            $command = @"
@echo off
start "" /b powershell.exe -NoProfile -NonInteractive -Command "`$PID | Set-Content -LiteralPath '$quotedChildPidPath'; Start-Sleep -Seconds 30"
:wait
if not exist "$childPidPath" goto wait
powershell.exe -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 5"
echo ready > "$parentExitPath"
exit /b 0
"@
            $scriptPath = Join-Path $script:HealthTestRoot 'leave-pipes-open.cmd'
            Set-Content -LiteralPath $scriptPath -Value $command -Encoding ASCII
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $result = $null
            $failure = $null
            try {
                try {
                    $result = Invoke-PackageCacheProcess -FilePath $scriptPath -Arguments @() `
                        -WorkingDirectory $script:HealthTestRoot -TimeoutSeconds 10
                }
                catch { $failure = $_ }
                $timer.Stop()

                $childPidPath | Should -Exist
                $parentExitPath | Should -Exist
                $timer.Elapsed.TotalSeconds | Should -BeLessThan 13.5
                if ($failure) { $failure.Exception.Message | Should -Match 'output streams timed out' }
                else {
                    $result.TimedOut | Should -BeTrue
                    $result.Error | Should -Match 'Output streams timed out'
                }
            }
            finally {
                if ([IO.File]::Exists($childPidPath)) {
                    $childPid = [int](Get-Content -LiteralPath $childPidPath -Raw)
                    if (Get-Process -Id $childPid -ErrorAction SilentlyContinue) {
                        Stop-Process -Id $childPid -Force
                    }
                }
            }
        }

        It 'passes batch-command arguments containing shell metacharacters unchanged' {
            $batch = Join-Path $script:HealthTestRoot 'echo-argument.cmd'
            Set-Content -LiteralPath $batch -Value "@echo off`r`necho(%1" -Encoding ASCII
            $argument = 'D:\packages\alice&bob\%DOTFILES_TEST_QUOTING%\!literal!\^caret'
            $original = $env:DOTFILES_TEST_QUOTING
            try {
                $env:DOTFILES_TEST_QUOTING = 'expanded'
                $result = Invoke-PackageCacheProcess -FilePath $batch -Arguments @($argument) `
                    -WorkingDirectory $script:HealthTestRoot
            }
            finally {
                $env:DOTFILES_TEST_QUOTING = $original
            }

            $result.ExitCode | Should -Be 0
            $result.Output | Should -Be "`"$argument`""
        }

        It 'rejects unsafe quote characters in batch-command arguments' {
            $batch = Join-Path $script:HealthTestRoot 'echo-argument.cmd'
            Set-Content -LiteralPath $batch -Value '@echo off' -Encoding ASCII

            { Invoke-PackageCacheProcess -FilePath $batch -Arguments @('bad"argument') } |
                Should -Throw '*quotes or line breaks*'
        }

        It 'keeps the chezmoi apply check warning-only when its interval is invalid' {
            $originalSource = $env:CHEZMOI_SOURCE_DIR
            $originalInterval = $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS
            $originalErrorAction = $ErrorActionPreference
            try {
                $env:CHEZMOI_SOURCE_DIR = Join-Path $script:HealthRepo 'home'
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = 'invalid'
                $scriptPath = Join-Path $script:HealthRepo 'home\.chezmoiscripts\windows\run_always_36-check-package-caches.ps1'

                $warnings = [Collections.Generic.List[object]]::new()
                { @(. $scriptPath 3>&1) | ForEach-Object { $warnings.Add($_) } } | Should -Not -Throw
                @($warnings | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count |
                    Should -Be 1
                "$($warnings[0])" | Should -Match 'DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS must be an integer from 0 to 8760\.'
            }
            finally {
                $env:CHEZMOI_SOURCE_DIR = $originalSource
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = $originalInterval
                $ErrorActionPreference = $originalErrorAction
            }
        }

        It 'keeps the chezmoi apply check warning-only when its state lock is unavailable' {
            $originalSource = $env:CHEZMOI_SOURCE_DIR
            $originalInterval = $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS
            $originalErrorAction = $ErrorActionPreference
            try {
                $env:CHEZMOI_SOURCE_DIR = Join-Path $script:HealthRepo 'home'
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = '24'
                $env:LOCALAPPDATA = $null
                $scriptPath = Join-Path $script:HealthRepo 'home\.chezmoiscripts\windows\run_always_36-check-package-caches.ps1'

                $warnings = [Collections.Generic.List[object]]::new()
                { @(. $scriptPath 3>&1) | ForEach-Object { $warnings.Add($_) } } | Should -Not -Throw
                @($warnings | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count |
                    Should -Be 1
                "$($warnings[0])" | Should -Match 'LOCALAPPDATA is not set'
            }
            finally {
                $env:CHEZMOI_SOURCE_DIR = $originalSource
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = $originalInterval
                $ErrorActionPreference = $originalErrorAction
            }
        }

        It 'reports an incomplete scan alongside other apply-time warnings' {
            $originalSource = $env:CHEZMOI_SOURCE_DIR
            $originalInterval = $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS
            $originalErrorAction = $ErrorActionPreference
            try {
                $env:CHEZMOI_SOURCE_DIR = Join-Path $script:HealthRepo 'home'
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = '24'
                [Environment]::SetEnvironmentVariable('NUGET_PACKAGES', 'C:\unexpected-cache', 'Process')
                Mock Get-PackageCacheSnapshot {
                    [pscustomobject]@{
                        Exists = $true; Complete = $false; PathUnsafe = $false
                        Files = @{}; Errors = @(); EntryCount = 1
                    }
                }
                $scriptPath = Join-Path $script:HealthRepo 'home\.chezmoiscripts\windows\run_always_36-check-package-caches.ps1'

                $warnings = @(. $scriptPath 3>&1 | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
                $nugetWarning = @($warnings | Where-Object { "$_" -match 'NuGet package-cache check' })

                $nugetWarning.Count | Should -Be 1
                "$($nugetWarning[0])" | Should -Match 'Process NUGET_PACKAGES'
                "$($nugetWarning[0])" | Should -Match 'bounded scan was incomplete'
            }
            finally {
                $env:CHEZMOI_SOURCE_DIR = $originalSource
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = $originalInterval
                $ErrorActionPreference = $originalErrorAction
            }
        }
    }

    It 'does nothing without a Dev Drive' {
        Mock Get-DevDrivePath { @() }
        Set-DevDrivePackageCache -Migrate
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'does nothing on non-Windows platforms even with an override' {
        Mock Test-DevDriveSupported { $false }
        Set-DevDrivePackageCache
        Should -Invoke Get-DevDrivePath -Times 0 -Exactly
    }

    It 'sets each cache in the user and current process environment on the detected drive' {
        Mock Get-DevDrivePath { @('E:\', 'F:\') }
        Set-DevDrivePackageCache
        foreach ($expectedName in @('NUGET_PACKAGES', 'UV_CACHE_DIR', 'npm_config_cache', 'PIP_CACHE_DIR')) {
            Should -Invoke Set-PackageCacheEnvironmentValue -Times 1 -Exactly -ParameterFilter {
                $Name -eq $expectedName -and $Target -eq 'User' -and $Value.StartsWith("E:\packages\$([Environment]::UserName)\")
            }
            Should -Invoke Set-PackageCacheEnvironmentValue -Times 1 -Exactly -ParameterFilter {
                $Name -eq $expectedName -and $Target -eq 'Process'
            }
        }
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke robocopy.exe -Times 0 -Exactly
    }

    It 'does not rewrite persistent values already configured' {
        Mock Get-PackageCacheEnvironmentValue {
            $folder = @{ NUGET_PACKAGES = 'nuget'; UV_CACHE_DIR = 'uv'; npm_config_cache = 'npm'; PIP_CACHE_DIR = 'pip' }[$Name]
            "D:\packages\$([Environment]::UserName)\$folder"
        }
        Set-DevDrivePackageCache
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly -ParameterFilter { $Target -eq 'User' }
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 4 -Exactly -ParameterFilter { $Target -eq 'Process' }
    }

    It 'changes nothing and never prompts under WhatIf' {
        Set-DevDrivePackageCache -Migrate -WhatIf
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'retains caches when migration is declined' {
        Set-DevDrivePackageCache -Migrate
        Should -Invoke Read-Host -Times 4 -Exactly
        Should -Invoke robocopy.exe -Times 0 -Exactly
    }

    It 'migrates only cache folders after individual confirmation' {
        Mock Read-Host { 'MOVE' }
        Set-DevDrivePackageCache -Migrate
        Should -Invoke robocopy.exe -Times 4 -Exactly
        Should -Invoke robocopy.exe -Times 4 -Exactly -ParameterFilter {
            $Options -contains '/MOVE' -and $Options -contains '/XJ' -and $Options -contains '/XJF' -and $Options -contains '/R:0'
        }
        Should -Invoke robocopy.exe -Times 1 -Exactly -ParameterFilter { $Source -eq "$env:USERPROFILE\.nuget\packages" }
        Should -Invoke robocopy.exe -Times 1 -Exactly -ParameterFilter { $Source -eq "$env:LOCALAPPDATA\uv\cache" }
    }

    It 'does not migrate custom cache locations' {
        Mock Get-PackageCacheEnvironmentValue { 'C:\custom-cache' }
        Set-DevDrivePackageCache -Migrate -WarningAction SilentlyContinue
        Should -Invoke robocopy.exe -Times 0 -Exactly
    }

    It 'rejects a linked destination before creating directories' {
        Mock Get-Item {
            [pscustomobject]@{
                Attributes = [IO.FileAttributes]::Directory
                Parent = [pscustomobject]@{ Attributes = [IO.FileAttributes]::ReparsePoint; FullName = 'D:\packages' }
            }
        } -ParameterFilter { $LiteralPath -like 'D:\packages*' }
        { Set-DevDrivePackageCache } | Should -Throw '*configure cache through a reparse point*'
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly
    }

    It 'rejects missing destinations beneath a linked existing ancestor' {
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like 'D:\packages\*' }
        Mock Get-Item {
            [pscustomobject]@{ Attributes = [IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint; FullName = 'D:\packages'; Parent = $null }
        } -ParameterFilter { $LiteralPath -eq 'D:\packages' }
        { Set-DevDrivePackageCache } | Should -Throw '*configure cache through a reparse point: D:\packages'
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly
    }

    It 'treats a default cache path with a trailing separator as the default' {
        Mock Get-PackageCacheEnvironmentValue { "$env:USERPROFILE\.nuget\packages\" } -ParameterFilter { $Name -eq 'NUGET_PACKAGES' }
        Mock Read-Host { 'MOVE' }
        Set-DevDrivePackageCache -Migrate -WarningVariable warnings -WarningAction SilentlyContinue
        $warnings | Should -BeNullOrEmpty
        Should -Invoke robocopy.exe -Times 1 -Exactly -ParameterFilter { $Source -eq "$env:USERPROFILE\.nuget\packages" }
    }

    It 'rejects a linked source or parent before prompting' {
        Mock Get-Item {
            [pscustomobject]@{
                Attributes = [IO.FileAttributes]::Directory
                Parent = [pscustomobject]@{ Attributes = [IO.FileAttributes]::ReparsePoint; FullName = 'C:\linked' }
            }
        } -ParameterFilter { $LiteralPath -eq "$env:USERPROFILE\.nuget\packages" }
        { Set-DevDrivePackageCache -Migrate } | Should -Throw '*migrate cache through a reparse point*'
        Should -Invoke New-Item -Times 1 -Exactly
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'rejects a destination nested inside the old cache' {
        Mock Get-DevDrivePath { "$env:USERPROFILE\.nuget\packages" }
        { Set-DevDrivePackageCache -Migrate } | Should -Throw '*must not overlap*'
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly
    }

    It 'reports migration failure without retrying or claiming completion' {
        Mock Read-Host { 'MOVE' }
        Mock robocopy.exe { $global:LASTEXITCODE = 8 }
        { Set-DevDrivePackageCache -Migrate } | Should -Throw '*migration failed*'
        Should -Invoke robocopy.exe -Times 1 -Exactly
    }

    It 'does not persist paths when directory creation fails' {
        Mock New-Item { throw 'Disk full' }
        { Set-DevDrivePackageCache } | Should -Throw '*Disk full*'
        Should -Invoke Set-PackageCacheEnvironmentValue -Times 0 -Exactly
    }
}
