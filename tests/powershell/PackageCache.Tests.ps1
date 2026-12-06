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

        It 'marks caches with no recent file writes as inactive' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            $file = Join-Path $cache.TargetPath 'old-package.nupkg'
            Set-Content -LiteralPath $file -Value 'old'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(-45))

            $result = @(Test-DevDrivePackageCache -Quick -InactiveDays 30)

            $result[0].DriveActivityStatus | Should -Be 'Inactive'
        }

        It 'throttles apply checks and supports disabling them with a zero interval' {
            Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 24 | Out-Null

            $throttled = @(Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 24)
            $disabled = @(Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours 0)

            $throttled[0].RunStatus | Should -Be 'Throttled'
            $disabled[0].RunStatus | Should -Be 'Disabled'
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

        It 'does not attribute probe changes when the before-scan was incomplete' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'package.nupkg') -Value 'cached'
            $state = @{
                Caches = @{
                    'NuGet:D' = [pscustomobject]@{ Files = @{}; PartialFiles = @{}; CompleteBaseline = $false }
                }
            }

            $result = Get-PackageCacheSnapshotAfterProbe -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10

            $result.Complete | Should -BeTrue
            $result.Comparable | Should -BeFalse
            $result.ChangedCount | Should -BeNullOrEmpty

            $state.Caches['NuGet:D'].PartialFiles = $null
            $state.Caches['NuGet:D'].CompleteBaseline = $true
            $result = Get-PackageCacheSnapshotAfterProbe -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10
            $result.Comparable | Should -BeTrue
            $result.ChangedCount | Should -Be 1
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

            Set-Content -LiteralPath $file -Value 'probe-write'
            [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow)
            $after = Get-PackageCacheSnapshotAfterProbe -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10
            $state.Caches['NuGet:D'].ProbeLastActivityUtc = Get-PackageCacheProbeActivityUtc `
                -Entry $state.Caches['NuGet:D'] -Snapshot $after
            $state.Caches['NuGet:D'].Files = $after.Files
            $state.Caches['NuGet:D'].PartialFiles = $null

            $next = Get-PackageCacheObservation -Key 'NuGet:D' -Path $cache.TargetPath `
                -State $state -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
                -BudgetMilliseconds 1000 -EntryLimit 10 -NowUtc ([datetime]::UtcNow) -InactiveDays 30

            $before.Inactive | Should -BeTrue
            $next.Inactive | Should -BeTrue
            $next.LastActivityUtc | Should -Be $before.LastActivityUtc
            $state.Caches['NuGet:D'].ProbeLastActivityUtc | Should -Not -BeNullOrEmpty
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
                [pscustomobject]@{ Status = 'Passed'; Detail = '' }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].DriveActivityStatus | Should -Be 'InactiveProbeWritesObserved'
            (ConvertTo-PackageCacheUtcDateTime $result[0].DriveLastActivityUtc) |
                Should -BeLessThan ([datetime]::UtcNow.AddDays(-30))
            $result[0].DriveProbeLastActivityUtc | Should -Not -BeNullOrEmpty
            $result[0].ProbeDCacheWrites | Should -Be 1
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
                [pscustomobject]@{ Status = 'Passed'; Detail = '' }
            }

            $result = @(Test-DevDrivePackageCache)

            $result[0].EffectiveConfigStatus | Should -Be 'Mismatch'
            $result[0].ProbeStatus | Should -Be 'NotRunMismatch'
            Should -Invoke Invoke-PackageCacheFunctionalProbe -Times 3 -Exactly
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
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '7.0.0'; Error = '' }
            }
            $passed = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' -TargetPath $cache.TargetPath
            $passed.Status | Should -Be 'Passed'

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

        It 'runs the functional probe from the caller directory and removes its workspace' {
            $cache = $script:Definitions[0]
            [void][IO.Directory]::CreateDirectory($cache.TargetPath)
            Set-Content -LiteralPath (Join-Path $cache.TargetPath 'package.nupkg') -Value 'cached'
            $script:ProbeWorkingDirectory = $null
            Mock Invoke-PackageCacheProcess {
                $script:ProbeWorkingDirectory = $WorkingDirectory
                @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                    Should -Be 1
                [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Output = '7.0.0'; Error = '' }
            }

            $result = Invoke-PackageCacheFunctionalProbe -Manager npm -Executable 'npm' `
                -TargetPath $cache.TargetPath -WorkingDirectory $script:TestDriveRoot

            $result.Status | Should -Be 'Passed'
            $script:ProbeWorkingDirectory | Should -Be $script:TestDriveRoot
            @(Get-ChildItem -LiteralPath $script:TestDriveRoot -Directory -Filter 'dotfiles-cache-check-*').Count |
                Should -Be 0
        }

        It 'terminates child processes when a package-manager command times out' {
            $childPidPath = Join-Path $script:HealthTestRoot 'child-process-id.txt'
            $quotedChildPidPath = $childPidPath.Replace("'", "''")
            $command = "@echo off`r`npowershell.exe -NoProfile -Command `"`$PID | Set-Content -LiteralPath '$quotedChildPidPath'; Start-Sleep -Seconds 30`"`r`n"
            $scriptPath = Join-Path $script:HealthTestRoot 'wait-for-child.cmd'
            Set-Content -LiteralPath $scriptPath -Value $command -Encoding ASCII

            $result = Invoke-PackageCacheProcess -FilePath $scriptPath -Arguments @() `
                -WorkingDirectory $script:HealthTestRoot -TimeoutSeconds 1

            $result.TimedOut | Should -BeTrue
            $childPidPath | Should -Exist
            $childPid = [int](Get-Content -LiteralPath $childPidPath -Raw)
            Get-Process -Id $childPid -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }

        It 'keeps the chezmoi apply check warning-only when its interval is invalid' {
            $originalSource = $env:CHEZMOI_SOURCE_DIR
            $originalInterval = $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS
            $originalErrorAction = $ErrorActionPreference
            try {
                $env:CHEZMOI_SOURCE_DIR = Join-Path $script:HealthRepo 'home'
                $env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS = 'invalid'
                $scriptPath = Join-Path $script:HealthRepo 'home\.chezmoiscripts\windows\run_always_36-check-package-caches.ps1'

                { . $scriptPath } | Should -Not -Throw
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
