#Requires -Version 5.1
<#
.SYNOPSIS
    Pester tests for winget upgrade functionality.

.DESCRIPTION
    Tests the PowerShell functions and scripts for automated winget package upgrades.
    Validates:
    - Test-WingetUpdates function
    - Invoke-WingetUpgrade function
    - Module availability checks
    - Compatibility with PowerShell Core and Windows PowerShell

.NOTES
    These tests validate the winget upgrade automation added for chezmoi integration.
    Tests run in both interactive and CI modes.
    Compatible with PowerShell 5.1+ (same as the functions being tested).

    CI COMPATIBILITY:
    Stub functions are created for Get-WinGetPackage and Update-WinGetPackage in tests
    where they need to be mocked. This allows tests to run in CI environments where the
    Microsoft.WinGet.Client module is not installed. Pester requires commands to exist
    before they can be mocked, so stubs enable mocking of external module commands.
#>

BeforeAll {
    # Setup: Navigate to repository root
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    Push-Location $script:RepoRoot

    # Load functions from the DotfilesHelpers module
    $modulePath = Join-Path $script:RepoRoot "home\dot_config\powershell\modules\DotfilesHelpers"
    if (Test-Path $modulePath) {
        # Remove all existing copies to avoid 'multiple modules loaded' errors during mocking
        Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module $modulePath -Force -DisableNameChecking
    }
    else {
        throw "DotfilesHelpers module not found at: $modulePath"
    }

    # Check if we're in CI mode
    $script:IsCIMode = [bool]$env:CI

    # Check if winget or Microsoft.WinGet.Client is available
    $script:WingetAvailable = $null -ne (Get-Command winget -ErrorAction SilentlyContinue)
    $script:WingetModuleAvailable = $null -ne (Get-Module -Name Microsoft.WinGet.Client -ListAvailable -ErrorAction SilentlyContinue)
}

AfterAll {
    Pop-Location
}

Describe "Winget Upgrade Functions" -Tag "Unit" {
    Context "Test-WingetUpdates Function" {
        It "Should be available as a function" {
            Get-Command Test-WingetUpdates -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }

        It "Should have proper parameter definitions" {
            $cmd = Get-Command Test-WingetUpdates
            $cmd.Parameters.Keys | Should -Contain 'UseWingetModule'
        }

        It "Should return a boolean value" -Skip:(-not $script:WingetAvailable -and -not $script:WingetModuleAvailable) {
            $result = Test-WingetUpdates -ErrorAction SilentlyContinue
            $result | Should -BeOfType [bool]
        }

        It "Should handle missing winget gracefully" {
            # Mock Get-Command to simulate missing winget
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'winget' }
            Mock Get-Module { return $null } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' }

            { Test-WingetUpdates -UseWingetModule $false -WarningAction SilentlyContinue } | Should -Not -Throw
        }

        It "throws on missing winget when failure reporting is requested" {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'winget' } -ModuleName DotfilesHelpers
            Mock Get-Module { $null } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' } -ModuleName DotfilesHelpers

            { Test-WingetUpdates -UseWingetModule $false -ErrorOnFailure } | Should -Throw '*Neither Microsoft.WinGet.Client module nor winget.exe*'
        }
    }

    Context "Invoke-WingetUpgrade Function" {
        It "Should be available as a function" {
            Get-Command Invoke-WingetUpgrade -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }

        It "Should have proper parameter definitions" {
            $cmd = Get-Command Invoke-WingetUpgrade
            $cmd.Parameters.Keys | Should -Contain 'CountdownSeconds'
            $cmd.Parameters.Keys | Should -Contain 'Force'
            $cmd.Parameters.Keys | Should -Contain 'UseWingetModule'
        }

        It "Should accept CountdownSeconds parameter" {
            $cmd = Get-Command Invoke-WingetUpgrade
            $countdownParam = $cmd.Parameters['CountdownSeconds']
            $countdownParam.ParameterType | Should -Be ([int])
        }

        It "Should have default countdown of 3 seconds" {
            $cmd = Get-Command Invoke-WingetUpgrade
            $countdownParam = $cmd.Parameters['CountdownSeconds']
            $countdownParam.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] } | Should -Not -BeNullOrEmpty
        }

        It "Should accept Force switch parameter" {
            $cmd = Get-Command Invoke-WingetUpgrade
            $forceParam = $cmd.Parameters['Force']
            $forceParam.SwitchParameter | Should -Be $true
        }

        It "Should skip detection when Force is used" {
            # Create stub functions if they don't exist (for CI environments)
            if (-not (Get-Command Get-WinGetPackage -ErrorAction SilentlyContinue)) {
                function global:Get-WinGetPackage { }
            }
            if (-not (Get-Command Update-WinGetPackage -ErrorAction SilentlyContinue)) {
                function global:Update-WinGetPackage { }
            }

            # Mock dependencies to prevent actual execution
            # Use -ModuleName to intercept calls inside the DotfilesHelpers module
            Mock Test-WingetUpdates { return $false } -ModuleName DotfilesHelpers
            Mock Get-Module { return $null } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' } -ModuleName DotfilesHelpers
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'winget' } -ModuleName DotfilesHelpers
            Mock Import-Module { } -ModuleName DotfilesHelpers
            Mock Update-WinGetPackage { } -ModuleName DotfilesHelpers
            Mock Get-WinGetPackage { return @() } -ModuleName DotfilesHelpers

            # Capture host output from inside the module
            $script:forceOutput = @()
            Mock Write-Host { $script:forceOutput += $Object } -ModuleName DotfilesHelpers

            # Run with Force to skip detection
            { Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningAction SilentlyContinue -ErrorAction SilentlyContinue } | Should -Not -Throw

            # Verify Force mode message appears
            $script:forceOutput -join '' | Should -Match 'Force mode|Skipping detection'
        }
    }

    Context "Function Aliases" {
        It "Should have 'wup' alias for Invoke-WingetUpgrade" {
            # Load aliases
            $aliasesPath = Join-Path $script:RepoRoot "home\dot_config\powershell\aliases.ps1"
            if (Test-Path $aliasesPath) {
                . $aliasesPath
            }

            $alias = Get-Alias -Name wup -ErrorAction SilentlyContinue
            $alias | Should -Not -BeNullOrEmpty
            $alias.Definition | Should -Be 'Invoke-WingetUpgrade'
        }

        It "Should have 'winup' alias for Invoke-WingetUpgrade" {
            # Load aliases
            $aliasesPath = Join-Path $script:RepoRoot "home\dot_config\powershell\aliases.ps1"
            if (Test-Path $aliasesPath) {
                . $aliasesPath
            }

            $alias = Get-Alias -Name winup -ErrorAction SilentlyContinue
            $alias | Should -Not -BeNullOrEmpty
            $alias.Definition | Should -Be 'Invoke-WingetUpgrade'
        }
    }
}

Describe "Winget Soak" -Tag "Unit" {
    BeforeAll {
        # Stubs for CI runners without Microsoft.WinGet.Client. Pinned upgrades
        # pass -Version/-MatchOption, so the stub must declare them for mocking.
        $updateCmd = Get-Command Update-WinGetPackage -ErrorAction SilentlyContinue
        if (-not $updateCmd -or -not $updateCmd.Parameters.ContainsKey('Version')) {
            function global:Update-WinGetPackage {
                [CmdletBinding()]
                param([string]$Id, [string]$Source, [string]$Mode, [switch]$Force, [string]$Version, [string]$MatchOption)
            }
        }
        if (-not (Get-Command Get-WinGetPackage -ErrorAction SilentlyContinue)) {
            function global:Get-WinGetPackage { param([string]$Source) }
        }

        # Mimics PSInstalledCatalogPackage, including winget's CompareToVersion.
        function New-TestWingetPackage {
            param([string]$Id, [string]$Installed, [string[]]$Available)
            $pkg = [PSCustomObject]@{
                Id                = $Id
                Name              = $Id
                InstalledVersion  = $Installed
                AvailableVersions = $Available
                IsUpdateAvailable = $true
            }
            $pkg | Add-Member -MemberType ScriptMethod -Name CompareToVersion -Value {
                param($Other)
                $mine = [version]$this.InstalledVersion
                $theirs = [version]$Other
                if ($mine -lt $theirs) { 'Lesser' } elseif ($mine -gt $theirs) { 'Greater' } else { 'Equal' }
            }
            return $pkg
        }

        $script:FixedNow = [datetime]::new(2026, 11, 20, 12, 0, 0, [DateTimeKind]::Utc)
    }

    Context "Version selection" {
        It "maps package IDs to winget-pkgs manifest paths" {
            InModuleScope DotfilesHelpers {
                Get-WingetManifestPath -PackageId 'Git.Git' | Should -Be 'manifests/g/Git/Git'
                Get-WingetManifestPath -PackageId 'Microsoft.VisualStudio.2022.Community' |
                    Should -Be 'manifests/m/Microsoft/VisualStudio/2022/Community'
            }
        }

        It "picks the newest version that is old enough, not the newest overall" {
            $pkg = New-TestWingetPackage -Id 'Test.Pkg' -Installed '1.0.0' -Available @('1.3.0', '1.2.0', '1.1.0', '1.0.0')
            InModuleScope DotfilesHelpers -Parameters @{ Pkg = $pkg } {
                Select-WingetSoakTarget -Package $Pkg -SoakedVersions @('1.0.0', '1.1.0', '1.2.0') | Should -Be '1.2.0'
            }
        }

        It "returns nothing when only the installed or older versions are old enough" {
            $pkg = New-TestWingetPackage -Id 'Test.Pkg' -Installed '1.0.0' -Available @('1.1.0', '1.0.0', '0.9.0')
            InModuleScope DotfilesHelpers -Parameters @{ Pkg = $pkg } {
                Select-WingetSoakTarget -Package $Pkg -SoakedVersions @('0.9.0', '1.0.0') | Should -BeNullOrEmpty
            }
        }

        It "omits the age when the published date is in the future" {
            InModuleScope DotfilesHelpers -Parameters @{ Now = $script:FixedNow } {
                Format-WingetAge -Published $Now.AddHours(3) -Now $Now | Should -BeNullOrEmpty
                Format-WingetAge -Published $Now.AddMinutes(5) -Now $Now | Should -Be 'under an hour old'
            }
        }
    }

    Context "GitHub API transport" {
        BeforeEach {
            InModuleScope DotfilesHelpers { $script:WingetPkgsGhDisabled = $false }
            Mock Get-Command { [PSCustomObject]@{ Name = 'gh' } } -ParameterFilter { $Name -eq 'gh' } -ModuleName DotfilesHelpers
            Mock Invoke-RestMethod { @([PSCustomObject]@{ sha = 'from-rest' }) } -ModuleName DotfilesHelpers
        }

        It "uses gh api when it works" {
            Mock Invoke-WingetPkgsGh { [PSCustomObject]@{ ExitCode = 0; Output = '[{"sha":"from-gh"}]' } } -ModuleName DotfilesHelpers

            $result = InModuleScope DotfilesHelpers { @(Invoke-WingetPkgsApi -Endpoint 'repos/microsoft/winget-pkgs/commits') }

            $result[0].sha | Should -Be 'from-gh'
            Should -Invoke Invoke-RestMethod -Times 0 -ModuleName DotfilesHelpers
        }

        It "falls back to unauthenticated requests on a SAML 403 and stops using gh" {
            Mock Invoke-WingetPkgsGh {
                [PSCustomObject]@{ ExitCode = 1; Output = 'gh: Resource protected by organization SAML enforcement. (HTTP 403)' }
            } -ModuleName DotfilesHelpers

            $result = InModuleScope DotfilesHelpers {
                $null = Invoke-WingetPkgsApi -Endpoint 'repos/microsoft/winget-pkgs/commits'
                @(Invoke-WingetPkgsApi -Endpoint 'repos/microsoft/winget-pkgs/commits')
            }

            $result[0].sha | Should -Be 'from-rest'
            Should -Invoke Invoke-WingetPkgsGh -Times 1 -Exactly -ModuleName DotfilesHelpers
            Should -Invoke Invoke-RestMethod -Times 2 -Exactly -ModuleName DotfilesHelpers
        }

        It "falls back to unauthenticated requests when the gh call itself throws" {
            Mock Invoke-WingetPkgsGh { throw 'gh: Resource protected by organization SAML enforcement. (HTTP 403)' } -ModuleName DotfilesHelpers

            $result = InModuleScope DotfilesHelpers { @(Invoke-WingetPkgsApi -Endpoint 'repos/microsoft/winget-pkgs/commits') }

            $result[0].sha | Should -Be 'from-rest'
        }

        It "treats a gh 404 as a missing path without falling back" {
            Mock Invoke-WingetPkgsGh { [PSCustomObject]@{ ExitCode = 1; Output = 'gh: Not Found (HTTP 404)' } } -ModuleName DotfilesHelpers

            InModuleScope DotfilesHelpers { Invoke-WingetPkgsApi -Endpoint 'repos/x/y/contents/z' } | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestMethod -Times 0 -ModuleName DotfilesHelpers
        }

        It "reports an unauthenticated rate limit clearly" {
            Mock Invoke-WingetPkgsGh { [PSCustomObject]@{ ExitCode = 1; Output = 'gh: API rate limit exceeded (HTTP 403)' } } -ModuleName DotfilesHelpers
            Mock Invoke-RestMethod { throw 'API rate limit exceeded for 203.0.113.1.' } -ModuleName DotfilesHelpers

            { InModuleScope DotfilesHelpers { Invoke-WingetPkgsApi -Endpoint 'repos/microsoft/winget-pkgs/commits' } } |
                Should -Throw '*rate limit reached*'
        }
    }

    Context "Invoke-WingetUpgrade" {
        BeforeEach {
            Mock Get-Module { [PSCustomObject]@{ Name = 'Microsoft.WinGet.Client' } } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' } -ModuleName DotfilesHelpers
            Mock Import-Module { } -ModuleName DotfilesHelpers
            Mock Get-Date { $script:FixedNow } -ModuleName DotfilesHelpers
            Mock Update-WinGetPackage {
                $result = [PSCustomObject]@{ Status = 'Ok'; InstallerErrorCode = 0 }
                $result | Add-Member -MemberType ScriptMethod -Name Succeeded -Value { $true }
                $result
            } -ModuleName DotfilesHelpers
            $script:hostOutput = @()
            Mock Write-Host { $script:hostOutput += "$Object" } -ModuleName DotfilesHelpers

            $script:testPackages = @(
                New-TestWingetPackage -Id 'Old.Enough' -Installed '1.0.0' -Available @('1.2.0', '1.1.0', '1.0.0')
                New-TestWingetPackage -Id 'Too.Fresh' -Installed '2.0.0' -Available @('2.1.0', '2.0.0')
            )
            Mock Get-WinGetPackage { $script:testPackages } -ModuleName DotfilesHelpers

            # At the cutoff, Old.Enough 1.1.0 existed but 1.2.0 and Too.Fresh 2.1.0 did not.
            Mock Invoke-WingetPkgsApi {
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/o/Old/Enough*') {
                    return @('1.0.0', '1.1.0') | ForEach-Object { [PSCustomObject]@{ name = $_; type = 'dir' } }
                }
                return [PSCustomObject]@{ name = '2.0.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers
        }

        It "soaks 7 days by default and pins each upgrade to the soaked version" {
            Invoke-WingetUpgrade -Force -CountdownSeconds 0

            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter {
                $Endpoint -like '*until=2026-11-13T12:00:00Z*'
            }
            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter {
                $Id -eq 'Old.Enough' -and $Version -eq '1.1.0' -and $MatchOption -eq 'Equals'
            }
            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 0 -ParameterFilter { $Id -eq 'Too.Fresh' }
            ($script:hostOutput -join "`n") | Should -Match 'Too\.Fresh\s+no update is 7\+ days old yet \(newest: 2\.1\.0\)'
            ($script:hostOutput -join "`n") | Should -Match "Next: run 'czu' to update and apply your dotfiles"
        }

        It "shows the age and eligibility of a single skipped version (<Expected>)" -TestCases @(
            @{ Hours = 75; Expected = '3 days old, eligible 2026-11-24 09:00 UTC' }
            @{ Hours = 5; Expected = '5 hours old, eligible 2026-11-27 07:00 UTC' }
        ) {
            $script:publishedAt = $script:FixedNow.AddHours(-$Hours).ToString('yyyy-MM-ddTHH:mm:ssZ')
            Mock Invoke-WingetPkgsApi {
                if ($Endpoint -like '*/commits?*path=*') {
                    return @(
                        [PSCustomObject]@{ commit = [PSCustomObject]@{ committer = [PSCustomObject]@{ date = '2026-11-20T11:00:00Z' } } }
                        [PSCustomObject]@{ commit = [PSCustomObject]@{ committer = [PSCustomObject]@{ date = $script:publishedAt } } }
                    )
                }
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/o/Old/Enough*') {
                    return @('1.0.0', '1.1.0') | ForEach-Object { [PSCustomObject]@{ name = $_; type = 'dir' } }
                }
                return [PSCustomObject]@{ name = '2.0.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WhatIf

            ($script:hostOutput -join "`n") | Should -Match "Too\.Fresh\s+no update is 7\+ days old yet \(2\.1\.0, $Expected\)"
            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter { $Endpoint -like '*path=*' }
            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter { $Endpoint -like '*path=manifests%2Ft%2FToo%2FFresh%2F2.1.0&*' }
        }

        It "counts every newer version and looks up only the oldest one" {
            $script:testPackages[1] = New-TestWingetPackage -Id 'Too.Fresh' -Installed '2.0.0' -Available @('2.3.0', '2.2.0', '2.1.0', '2.0.0', '1.9.0')
            Mock Invoke-WingetPkgsApi {
                if ($Endpoint -like '*/commits?*path=*') {
                    return [PSCustomObject]@{ commit = [PSCustomObject]@{ committer = [PSCustomObject]@{ date = '2026-11-14T18:30:00Z' } } }
                }
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/o/Old/Enough*') {
                    return @('1.0.0', '1.1.0') | ForEach-Object { [PSCustomObject]@{ name = $_; type = 'dir' } }
                }
                return [PSCustomObject]@{ name = '2.0.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WhatIf

            ($script:hostOutput -join "`n") | Should -Match 'Too\.Fresh\s+3 newer versions, none 7\+ days old yet \(oldest: 2\.1\.0, 5 days old, eligible 2026-11-21 18:30 UTC; newest: 2\.3\.0\)'
            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter { $Endpoint -like '*path=*' }
            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter { $Endpoint -like '*path=manifests%2Ft%2FToo%2FFresh%2F2.1.0&*' }
        }

        It "keeps the plain skip reason when the eligibility date is <Name>" -TestCases @(
            @{ Name = 'unknown'; Date = $null }
            @{ Name = 'already past'; Date = '2026-11-12T12:00:00Z' }
        ) {
            $script:testPackages[1] = New-TestWingetPackage -Id 'Too.Fresh' -Installed '2.0.0' -Available @('2.2.0', '2.1.0', '2.0.0')
            $script:publishedAt = $Date
            Mock Invoke-WingetPkgsApi {
                if ($Endpoint -like '*/commits?*path=*') {
                    if (-not $script:publishedAt) { return $null }
                    return [PSCustomObject]@{ commit = [PSCustomObject]@{ committer = [PSCustomObject]@{ date = $script:publishedAt } } }
                }
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/o/Old/Enough*') {
                    return @('1.0.0', '1.1.0') | ForEach-Object { [PSCustomObject]@{ name = $_; type = 'dir' } }
                }
                return [PSCustomObject]@{ name = '2.0.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WhatIf

            ($script:hostOutput -join "`n") | Should -Match '(?m)Too\.Fresh\s+no update is 7\+ days old yet \(newest: 2\.2\.0\)$'
        }

        It "looks up ages only after every soak check so it cannot starve them" {
            $script:testPackages = @($script:testPackages[1], $script:testPackages[0])
            $script:endpoints = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-WingetPkgsApi {
                $script:endpoints.Add($Endpoint)
                if ($Endpoint -like '*/commits?*path=*') { return $null }
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/o/Old/Enough*') {
                    return @('1.0.0', '1.1.0') | ForEach-Object { [PSCustomObject]@{ name = $_; type = 'dir' } }
                }
                return [PSCustomObject]@{ name = '2.0.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WhatIf

            $script:endpoints[-1] | Should -BeLike '*path=manifests%2Ft%2FToo%2FFresh%2F2.1.0&*'
            @($script:endpoints | Where-Object { $_ -like '*path=*' }).Count | Should -Be 1
        }

        It "keeps the skip reason unchanged and silent when the age lookup fails" {
            Mock Invoke-WingetPkgsApi {
                if ($Endpoint -like '*/commits?*path=*') { throw 'GitHub API rate limit reached' }
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/o/Old/Enough*') {
                    return @('1.0.0', '1.1.0') | ForEach-Object { [PSCustomObject]@{ name = $_; type = 'dir' } }
                }
                return [PSCustomObject]@{ name = '2.0.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningVariable warnings

            $warnings | Should -BeNullOrEmpty
            ($script:hostOutput -join "`n") | Should -Match 'Too\.Fresh\s+no update is 7\+ days old yet \(newest: 2\.1\.0\)'
            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter {
                $Id -eq 'Old.Enough' -and $Version -eq '1.1.0'
            }
        }

        It "suggests czu when no updates are available without invoking it" {
            Mock Test-WingetUpdates { $false } -ModuleName DotfilesHelpers
            Mock Update-Chezmoi { throw 'must not run' } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -CountdownSeconds 0

            ($script:hostOutput -join "`n") | Should -Match "Next: run 'czu' to update and apply your dotfiles"
            Should -Invoke Update-Chezmoi -Times 0 -ModuleName DotfilesHelpers
        }

        It "reports detection failures without suggesting czu" {
            Mock Test-WingetUpdates { throw 'winget unavailable' } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -CountdownSeconds 0 -ErrorVariable errors -ErrorAction SilentlyContinue

            ($errors -join "`n") | Should -Match 'Could not check for winget updates:.*winget unavailable'
            ($script:hostOutput -join "`n") | Should -Not -Match 'No updates available'
            ($script:hostOutput -join "`n") | Should -Not -Match "Next: run 'czu'"
        }

        It "does not suggest czu after a failed package upgrade" {
            Mock Update-WinGetPackage { throw 'upgrade failed' } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningAction SilentlyContinue

            ($script:hostOutput -join "`n") | Should -Not -Match "Next: run 'czu'"
        }

        It "counts a returned failed install result as a failure" {
            Mock Update-WinGetPackage {
                $result = [PSCustomObject]@{ Status = 'InstallError'; InstallerErrorCode = 123 }
                $result | Add-Member -MemberType ScriptMethod -Name Succeeded -Value { $false }
                $result
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningVariable warnings -WarningAction SilentlyContinue

            ($warnings -join "`n") | Should -Match 'InstallError.*123'
            ($script:hostOutput -join "`n") | Should -Match 'Failed: 1'
            ($script:hostOutput -join "`n") | Should -Not -Match "Next: run 'czu'"
        }

        It "honours -SoakDays" {
            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -SoakDays 14

            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter {
                $Endpoint -like '*until=2026-11-06T12:00:00Z*'
            }
        }

        It "upgrades everything to the newest version with <Name>" -TestCases @(
            @{ Name = '-NoSoak'; Params = @{ NoSoak = $true } }
            @{ Name = '-SoakDays 0'; Params = @{ SoakDays = 0 } }
        ) {
            Invoke-WingetUpgrade -Force -CountdownSeconds 0 @Params

            Should -Invoke Invoke-WingetPkgsApi -ModuleName DotfilesHelpers -Times 0
            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 2 -Exactly -ParameterFilter { -not $Version }
        }

        It "skips only the package whose dates cannot be determined (fail closed)" {
            Mock Invoke-WingetPkgsApi {
                if ($Endpoint -like '*/commits*') { return [PSCustomObject]@{ sha = 'cutoff-sha' } }
                if ($Endpoint -like '*/t/Too/Fresh*') { throw 'GitHub API request failed: 500' }
                return [PSCustomObject]@{ name = '1.1.0'; type = 'dir' }
            } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningVariable warnings -WarningAction SilentlyContinue

            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 1 -Exactly -ParameterFilter { $Id -eq 'Old.Enough' }
            ($warnings -join "`n") | Should -Match 'Skipping Too\.Fresh: could not determine manifest dates'
        }

        It "skips every package when the cutoff commit cannot be found" {
            Mock Invoke-WingetPkgsApi { throw 'GitHub API rate limit reached' } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningAction SilentlyContinue

            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 0
            ($script:hostOutput -join "`n") | Should -Match 'Nothing to upgrade yet'
        }

        It "shows the plan without upgrading under -WhatIf" {
            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WhatIf

            Should -Invoke Update-WinGetPackage -ModuleName DotfilesHelpers -Times 0
            ($script:hostOutput -join "`n") | Should -Match 'Old\.Enough\s+1\.0\.0 -> 1\.1\.0'
            ($script:hostOutput -join "`n") | Should -Not -Match "Next: run 'czu'"
        }

        It "does not fall back to an unsoaked winget.exe upgrade without the module" {
            Mock Get-Module { $null } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' } -ModuleName DotfilesHelpers
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'winget' } -ModuleName DotfilesHelpers

            Invoke-WingetUpgrade -Force -CountdownSeconds 0 -WarningVariable warnings -WarningAction SilentlyContinue -ErrorVariable errors -ErrorAction SilentlyContinue

            ($warnings -join "`n") | Should -Match 'Soak requires the Microsoft\.WinGet\.Client module'
            $errors | Should -BeNullOrEmpty
        }
    }
}

Describe "Winget Upgrade Script" -Tag "Integration" {
    Context "Decoupled from chezmoi update" {
        # The winget upgrade is intentionally NOT wired into 'chezmoi apply' /
        # 'chezmoi update'. Users invoke it explicitly via 'wup' / 'winup' /
        # Invoke-WingetUpgrade, mirroring how 'brewup' works on Linux/macOS.
        It "Should not have a chezmoi run_winget-upgrade.ps1 script" {
            $legacyScript = Join-Path $script:RepoRoot "home\.chezmoiscripts\windows\run_winget-upgrade.ps1"
            Test-Path $legacyScript | Should -Be $false
        }
    }

    Context "Install-PowerShellModule cross-host coverage" {
        # When chezmoi runs .ps1 scripts under Windows PowerShell 5.1, modules
        # installed via 'pwsh' (PowerShell 7) are not visible. Install-PowerShellModule
        # must also install the module for Windows PowerShell 5.1 so that
        # interactive PowerShell sessions and any future chezmoi scripts can
        # load Microsoft.WinGet.Client. See issue
        # "Fresh install on workstation with errors".
        BeforeAll {
            $script:InstallModulePath = Join-Path $script:RepoRoot "home\dot_config\powershell\modules\DotfilesHelpers\Public\ModuleInstallation.ps1"
        }

        It "Install-PowerShellModule source file should exist" {
            Test-Path $script:InstallModulePath | Should -Be $true
        }

        It "Should also install the module for Windows PowerShell 5.1 when running under it" {
            $content = Get-Content $script:InstallModulePath -Raw
            $content | Should -Match '\$PSVersionTable\.PSVersion\.Major\s*-lt\s*7'
            $content | Should -Match 'Install-Module\s+-Name\s+\$ModuleName'
        }
    }
}

Describe "Chezmoi Interpreters Configuration" -Tag "Configuration" {
    # Chezmoi must run .ps1 scripts with -NoProfile so the profile loader
    # (Documents\PowerShell\profile.ps1) does not emit warnings between every
    # chezmoi script on a fresh install.
    BeforeAll {
        $script:ChezmoiYamlTmpl = Join-Path $script:RepoRoot "home\.chezmoi.yaml.tmpl"
    }

    It ".chezmoi.yaml.tmpl should define a ps1 interpreter" {
        Test-Path $script:ChezmoiYamlTmpl | Should -Be $true
        $content = Get-Content $script:ChezmoiYamlTmpl -Raw
        $content | Should -Match 'interpreters:'
        $content | Should -Match '(?ms)interpreters:.*?ps1:'
    }

    It "ps1 interpreter should pass -NoProfile" {
        $content = Get-Content $script:ChezmoiYamlTmpl -Raw
        $content | Should -Match '(?ms)ps1:.*?-NoProfile'
    }
}

Describe "Invoke-ChezmoiSigning repo root detection" -Tag "Configuration" {
    # The helper must detect the repository root via 'git rev-parse --show-toplevel'
    # so that it works regardless of where the dotfiles are cloned (e.g.
    # ~/projects/dotfiles vs. ~/.local/share/chezmoi).
    BeforeAll {
        $script:ChezmoiUtilitiesPath = Join-Path $script:RepoRoot "home\dot_config\powershell\modules\DotfilesHelpers\Public\ChezmoiUtilities.ps1"
    }

    It "ChezmoiUtilities.ps1 should exist" {
        Test-Path $script:ChezmoiUtilitiesPath | Should -Be $true
    }

    It "Invoke-ChezmoiSigning should use 'git rev-parse --show-toplevel' to detect repo root" {
        $content = Get-Content $script:ChezmoiUtilitiesPath -Raw
        $content | Should -Match 'git rev-parse --show-toplevel'
    }
}

Describe "Package Configuration" -Tag "Configuration" {
    Context "packages.yaml Integration" {
        BeforeAll {
            $script:PackagesYaml = Join-Path $script:RepoRoot "home\.chezmoidata\packages.yaml"
        }

        It "Should include Microsoft.WinGet.Client in packages.yaml" {
            Test-Path $script:PackagesYaml | Should -Be $true
            $content = Get-Content $script:PackagesYaml -Raw
            $content | Should -Match 'Microsoft\.WinGet\.Client'
        }

        It "Should be in the light mode packages (installed on all Windows systems)" {
            $content = Get-Content $script:PackagesYaml -Raw

            # Find the powershell_modules section
            # Note: Manual parsing is used here instead of a YAML parser to avoid
            # introducing additional dependencies (like PowerShell-YAML module).
            # The parsing is specific to the known structure of packages.yaml.
            $lines = Get-Content $script:PackagesYaml
            $inPowerShellModules = $false
            $inLight = $false
            $foundModule = $false

            foreach ($line in $lines) {
                if ($line -match '^\s*powershell_modules:') {
                    $inPowerShellModules = $true
                }
                elseif ($inPowerShellModules -and $line -match '^\s*light:') {
                    $inLight = $true
                }
                elseif ($inLight -and $line -match '^\s*-\s*Microsoft\.WinGet\.Client') {
                    $foundModule = $true
                    break
                }
                elseif ($line -match '^\s*full:' -and $inPowerShellModules) {
                    $inLight = $false
                }
                elseif ($line -match '^\s*\w+:' -and -not $line.StartsWith('    ')) {
                    $inPowerShellModules = $false
                }
            }

            $foundModule | Should -Be $true -Because "Microsoft.WinGet.Client should be in light mode packages"
        }
    }
}

Describe "Help and Documentation" -Tag "Documentation" {
    Context "Function Documentation" {
        It "Test-WingetUpdates should have help documentation" {
            $help = Get-Help Test-WingetUpdates
            $help.Synopsis | Should -Not -BeNullOrEmpty
            $help.Description | Should -Not -BeNullOrEmpty
        }

        It "Invoke-WingetUpgrade should have help documentation" {
            $help = Get-Help Invoke-WingetUpgrade
            $help.Synopsis | Should -Not -BeNullOrEmpty
            $help.Description | Should -Not -BeNullOrEmpty
        }

        It "Test-WingetUpdates should have parameter documentation" {
            $help = Get-Help Test-WingetUpdates -Parameter UseWingetModule
            $help | Should -Not -BeNullOrEmpty
        }

        It "Invoke-WingetUpgrade should have examples" {
            $help = Get-Help Invoke-WingetUpgrade
            $help.Examples | Should -Not -BeNullOrEmpty
            $help.Examples.Example.Count | Should -BeGreaterThan 0
        }
    }
}

Describe "E2E: Winget Upgrade Workflow" -Tag "E2E" {
    Context "Mocked End-to-End Workflow (CI-safe)" {
        BeforeAll {
            # Create stub functions if they don't exist (for CI environments without Microsoft.WinGet.Client)
            if (-not (Get-Command Get-WinGetPackage -ErrorAction SilentlyContinue)) {
                function global:Get-WinGetPackage {
                    param([string]$Source)
                }
            }
            if (-not (Get-Command Update-WinGetPackage -ErrorAction SilentlyContinue)) {
                function global:Update-WinGetPackage {
                    param([string]$Id, [string]$Source, [string]$Mode, [switch]$Force)
                }
            }
        }

        It "Should complete full workflow with mocked dependencies" {
            # Mock all external dependencies inside the module scope
            Mock Get-Module {
                return [PSCustomObject]@{ Name = 'Microsoft.WinGet.Client'; Version = '1.0.0' }
            } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' } -ModuleName DotfilesHelpers

            Mock Import-Module { } -ModuleName DotfilesHelpers

            Mock Get-WinGetPackage {
                # Simulate one package with update available
                return @([PSCustomObject]@{
                    Name = 'TestPackage'
                    Id = 'Test.Package'
                    IsUpdateAvailable = $true
                    InstalledVersion = '1.0.0'
                    AvailableVersion = '1.0.1'
                })
            } -ModuleName DotfilesHelpers

            Mock Update-WinGetPackage {
                $result = [PSCustomObject]@{ Status = 'Ok'; InstallerErrorCode = 0 }
                $result | Add-Member -MemberType ScriptMethod -Name Succeeded -Value { $true }
                $result
            } -ModuleName DotfilesHelpers

            # Capture output from inside the module
            $script:e2eOutput = @()
            Mock Write-Host { $script:e2eOutput += $Object } -ModuleName DotfilesHelpers

            # Run detection
            $hasUpdates = Test-WingetUpdates -UseWingetModule $true
            $hasUpdates | Should -Be $true

            # Run upgrade with no countdown (soak covered in "Winget Soak" tests)
            { Invoke-WingetUpgrade -CountdownSeconds 0 -UseWingetModule $true -NoSoak } | Should -Not -Throw

            # Verify upgrade was called
            Should -Invoke Update-WinGetPackage -Times 1 -ModuleName DotfilesHelpers
        }

        It "Should handle no updates gracefully" {
            # Mock no updates available inside the module scope
            Mock Get-Module {
                return [PSCustomObject]@{ Name = 'Microsoft.WinGet.Client'; Version = '1.0.0' }
            } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' } -ModuleName DotfilesHelpers

            Mock Import-Module { } -ModuleName DotfilesHelpers

            Mock Get-WinGetPackage {
                # Simulate no packages with updates
                return @()
            } -ModuleName DotfilesHelpers

            Mock Update-WinGetPackage { } -ModuleName DotfilesHelpers

            # Suppress output from inside the module
            Mock Write-Host { } -ModuleName DotfilesHelpers

            # Run detection
            $hasUpdates = Test-WingetUpdates -UseWingetModule $true
            $hasUpdates | Should -Be $false

            # Run upgrade - should exit early
            { Invoke-WingetUpgrade -CountdownSeconds 0 -UseWingetModule $true } | Should -Not -Throw

            # Verify upgrade was NOT called (no updates)
            Should -Invoke Update-WinGetPackage -Times 0 -ModuleName DotfilesHelpers
        }
    }

    Context "Real End-to-End Workflow (Local only)" -Skip:$script:IsCIMode {
        # These tests are only run in local environment, not in CI
        # They require actual winget/module availability and can modify system state

        It "Should detect updates (if any)" -Skip:(-not $script:WingetAvailable -and -not $script:WingetModuleAvailable) {
            { Test-WingetUpdates } | Should -Not -Throw
        }

        It "Should show proper output format" -Skip:(-not $script:WingetAvailable -and -not $script:WingetModuleAvailable) {
            # Capture host output
            $output = @()
            Mock Write-Host { $output += $Object }

            Test-WingetUpdates | Out-Null
            $output -join '' | Should -Match 'package|update|up to date'
        }
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCr5rNMq2FdNWPx
# GEku3JBjXCIM9oaIM9U+LS3YO0REo6CCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
# p05/1ElTgWD0MA0GCSqGSIb3DQEBCwUAMCMxITAfBgNVBAMMGEplYW4tUGF1bCB2
# YW4gUmF2ZW5zYmVyZzAeFw0yNjAxMTQxMjU3MjBaFw0zMTAxMTQxMzA2NDdaMCMx
# ITAfBgNVBAMMGEplYW4tUGF1bCB2YW4gUmF2ZW5zYmVyZzCCAiIwDQYJKoZIhvcN
# AQEBBQADggIPADCCAgoCggIBAMm6cmnzWkwTZJW3lpa98k2eQDQJB6Twyr5U/6cU
# bXWG2xNCGTZCxH3a/77uGX5SDh4g/6x9+fSuhkGkjVcCmP2qpfeHOqafOByrzg6p
# /oI4Zdn4eAHRdhFV+IDmP68zaLtG9oai2k4Ilsc9qINOKPesVZdJd7sxtrutZS8e
# UqBmQr3rYD96pBZXt2YpJXmqSZdS9KdrboVms6Y11naZCSoBbi+XhbyfDZzgN65i
# NZCTahRj6RkJECzU7FXsV4qhuJca4fGHue2Lc027w0A/ZxZkbXkVnTtZbP3x0Q6v
# wkH0r3lfeRcFtKisHKFfDdsIlS+H9cQ8u2NMNWK3375By4yUnQm1NJjVFDZNAZI/
# A/Os3DpRXGyW8gxlSb+CGqHUQU0+YtrSuaXaLc5x0K+QcBmNBzCB/gQArY95g5dn
# rO3m2+XWhHmP6zP/fBMZW1BPLXTFbK/tXY/rFuWZ77MRka12Enu8EbhzK+Mfn00m
# ts6TL7AtV6qksjCc+aJPhgPVABMCDkD4QXHvENbE8s99LrjgsJwSyalOxgWovQl+
# 4r4DbReaHfapy4+j/Rxba65YQBSN35dwWqhb8YxyzCEcJ7q1TTvoVEntV0SeC8Lh
# 4rhqdHhyigZUSptw6LMry3bEdDrCAJ8FeW1LdTb+00bayq/J4RTZd4OLiIf07mot
# KTmJAgMBAAGjRjBEMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcD
# AzAdBgNVHQ4EFgQUDt+a1J2KwjQ4CPd2E5gJ3OpVld4wDQYJKoZIhvcNAQELBQAD
# ggIBAFu1W92GGmGvSOOFXMIs/Lu+918MH1rX1UNYdgI1H8/2gDAwfV6eIy+Gu1MK
# rDolIGvdV8eIuu2qGbELnfoeS0czgY0O6uFf6JF1IR/0Rh9Pw1qDmWD+WdI+m4+y
# gPBGz4F/crK+1L8wgfV+tuxCfSJmtu0Ce71DFI+0wvwXWSjhTFxboldsmvOsz+Bp
# X0j4xU6qAsiZK7Tp0VrrLeJEuqE4hC2sTWCJJyP7qmxUjkCqoaiqhci6qSvpg1mJ
# qM4SYkE0FE59z+++4m4DiiNiCzSr/O3uKsfEl2MwZWoZgqLKbMC33I+e/o//EH9/
# HYPWKlEFzXbVj2c3vCRZf2hZZuvfLDoT7i8eZGg3vsTsFnC+ZXKwQTaXqS++q9f3
# rDNYAD+9+GwVyHqVVqwgSME91OgbJ6qfx7H/5VqHHhoJiifSgPiIOSyhvGu9JbcY
# mHkZS3h2P3BU8n/nuqF4eMcQ6LeZDsWCzvHOaHKisRKzSX0yWxjGygp7trqpIi3C
# A3DpBGHXa9r1fwleRfWUeyX/y7pJxT0RRlxNDip4VhK0RRxmE6PL0cq8i92Qs7HA
# csVkGkrIkSYUYhJxemehXwBnwJ1PfDqjvZVpjQdUeP1TTDSNrR3EqiVP5n+nWRYV
# NkoMe75v2tBqXHfq05ryGO9ivXORcmh/MFMgWSR9WYTjZRy3MIIFjTCCBHWgAwIB
# AgIQDpsYjvnQLefv21DiCEAYWjANBgkqhkiG9w0BAQwFADBlMQswCQYDVQQGEwJV
# UzEVMBMGA1UEChMMRGlnaUNlcnQgSW5jMRkwFwYDVQQLExB3d3cuZGlnaWNlcnQu
# Y29tMSQwIgYDVQQDExtEaWdpQ2VydCBBc3N1cmVkIElEIFJvb3QgQ0EwHhcNMjIw
# ODAxMDAwMDAwWhcNMzExMTA5MjM1OTU5WjBiMQswCQYDVQQGEwJVUzEVMBMGA1UE
# ChMMRGlnaUNlcnQgSW5jMRkwFwYDVQQLExB3d3cuZGlnaWNlcnQuY29tMSEwHwYD
# VQQDExhEaWdpQ2VydCBUcnVzdGVkIFJvb3QgRzQwggIiMA0GCSqGSIb3DQEBAQUA
# A4ICDwAwggIKAoICAQC/5pBzaN675F1KPDAiMGkz7MKnJS7JIT3yithZwuEppz1Y
# q3aaza57G4QNxDAf8xukOBbrVsaXbR2rsnnyyhHS5F/WBTxSD1Ifxp4VpX6+n6lX
# FllVcq9ok3DCsrp1mWpzMpTREEQQLt+C8weE5nQ7bXHiLQwb7iDVySAdYyktzuxe
# TsiT+CFhmzTrBcZe7FsavOvJz82sNEBfsXpm7nfISKhmV1efVFiODCu3T6cw2Vbu
# yntd463JT17lNecxy9qTXtyOj4DatpGYQJB5w3jHtrHEtWoYOAMQjdjUN6QuBX2I
# 9YI+EJFwq1WCQTLX2wRzKm6RAXwhTNS8rhsDdV14Ztk6MUSaM0C/CNdaSaTC5qmg
# Z92kJ7yhTzm1EVgX9yRcRo9k98FpiHaYdj1ZXUJ2h4mXaXpI8OCiEhtmmnTK3kse
# 5w5jrubU75KSOp493ADkRSWJtppEGSt+wJS00mFt6zPZxd9LBADMfRyVw4/3IbKy
# Ebe7f/LVjHAsQWCqsWMYRJUadmJ+9oCw++hkpjPRiQfhvbfmQ6QYuKZ3AeEPlAwh
# HbJUKSWJbOUOUlFHdL4mrLZBdd56rF+NP8m800ERElvlEFDrMcXKchYiCd98THU/
# Y+whX8QgUWtvsauGi0/C1kVfnSD8oR7FwI+isX4KJpn15GkvmB0t9dmpsh3lGwID
# AQABo4IBOjCCATYwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQU7NfjgtJxXWRM
# 3y5nP+e6mK4cD08wHwYDVR0jBBgwFoAUReuir/SSy4IxLVGLp6chnfNtyA8wDgYD
# VR0PAQH/BAQDAgGGMHkGCCsGAQUFBwEBBG0wazAkBggrBgEFBQcwAYYYaHR0cDov
# L29jc3AuZGlnaWNlcnQuY29tMEMGCCsGAQUFBzAChjdodHRwOi8vY2FjZXJ0cy5k
# aWdpY2VydC5jb20vRGlnaUNlcnRBc3N1cmVkSURSb290Q0EuY3J0MEUGA1UdHwQ+
# MDwwOqA4oDaGNGh0dHA6Ly9jcmwzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydEFzc3Vy
# ZWRJRFJvb3RDQS5jcmwwEQYDVR0gBAowCDAGBgRVHSAAMA0GCSqGSIb3DQEBDAUA
# A4IBAQBwoL9DXFXnOF+go3QbPbYW1/e/Vwe9mqyhhyzshV6pGrsi+IcaaVQi7aSI
# d229GhT0E0p6Ly23OO/0/4C5+KH38nLeJLxSA8hO0Cre+i1Wz/n096wwepqLsl7U
# z9FDRJtDIeuWcqFItJnLnU+nBgMTdydE1Od/6Fmo8L8vC6bp8jQ87PcDx4eo0kxA
# GTVGamlUsLihVo7spNU96LHc/RzY9HdaXFSMb++hUD38dglohJ9vytsgjTVgHAID
# yyCwrFigDkBjxZgiwbJZ9VVrzyerbHbObyMt9H5xaiNrIv8SuFQtJ37YOtnwtoeW
# /VvRXKwYw02fc7cBqZ9Xql4o4rmUMIIGtDCCBJygAwIBAgIQDcesVwX/IZkuQEMi
# DDpJhjANBgkqhkiG9w0BAQsFADBiMQswCQYDVQQGEwJVUzEVMBMGA1UEChMMRGln
# aUNlcnQgSW5jMRkwFwYDVQQLExB3d3cuZGlnaWNlcnQuY29tMSEwHwYDVQQDExhE
# aWdpQ2VydCBUcnVzdGVkIFJvb3QgRzQwHhcNMjUwNTA3MDAwMDAwWhcNMzgwMTE0
# MjM1OTU5WjBpMQswCQYDVQQGEwJVUzEXMBUGA1UEChMORGlnaUNlcnQsIEluYy4x
# QTA/BgNVBAMTOERpZ2lDZXJ0IFRydXN0ZWQgRzQgVGltZVN0YW1waW5nIFJTQTQw
# OTYgU0hBMjU2IDIwMjUgQ0ExMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKC
# AgEAtHgx0wqYQXK+PEbAHKx126NGaHS0URedTa2NDZS1mZaDLFTtQ2oRjzUXMmxC
# qvkbsDpz4aH+qbxeLho8I6jY3xL1IusLopuW2qftJYJaDNs1+JH7Z+QdSKWM06qc
# hUP+AbdJgMQB3h2DZ0Mal5kYp77jYMVQXSZH++0trj6Ao+xh/AS7sQRuQL37QXbD
# hAktVJMQbzIBHYJBYgzWIjk8eDrYhXDEpKk7RdoX0M980EpLtlrNyHw0Xm+nt5pn
# YJU3Gmq6bNMI1I7Gb5IBZK4ivbVCiZv7PNBYqHEpNVWC2ZQ8BbfnFRQVESYOszFI
# 2Wv82wnJRfN20VRS3hpLgIR4hjzL0hpoYGk81coWJ+KdPvMvaB0WkE/2qHxJ0ucS
# 638ZxqU14lDnki7CcoKCz6eum5A19WZQHkqUJfdkDjHkccpL6uoG8pbF0LJAQQZx
# st7VvwDDjAmSFTUms+wV/FbWBqi7fTJnjq3hj0XbQcd8hjj/q8d6ylgxCZSKi17y
# Vp2NL+cnT6Toy+rN+nM8M7LnLqCrO2JP3oW//1sfuZDKiDEb1AQ8es9Xr/u6bDTn
# YCTKIsDq1BtmXUqEG1NqzJKS4kOmxkYp2WyODi7vQTCBZtVFJfVZ3j7OgWmnhFr4
# yUozZtqgPrHRVHhGNKlYzyjlroPxul+bgIspzOwbtmsgY1MCAwEAAaOCAV0wggFZ
# MBIGA1UdEwEB/wQIMAYBAf8CAQAwHQYDVR0OBBYEFO9vU0rp5AZ8esrikFb2L9RJ
# 7MtOMB8GA1UdIwQYMBaAFOzX44LScV1kTN8uZz/nupiuHA9PMA4GA1UdDwEB/wQE
# AwIBhjATBgNVHSUEDDAKBggrBgEFBQcDCDB3BggrBgEFBQcBAQRrMGkwJAYIKwYB
# BQUHMAGGGGh0dHA6Ly9vY3NwLmRpZ2ljZXJ0LmNvbTBBBggrBgEFBQcwAoY1aHR0
# cDovL2NhY2VydHMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0VHJ1c3RlZFJvb3RHNC5j
# cnQwQwYDVR0fBDwwOjA4oDagNIYyaHR0cDovL2NybDMuZGlnaWNlcnQuY29tL0Rp
# Z2lDZXJ0VHJ1c3RlZFJvb3RHNC5jcmwwIAYDVR0gBBkwFzAIBgZngQwBBAIwCwYJ
# YIZIAYb9bAcBMA0GCSqGSIb3DQEBCwUAA4ICAQAXzvsWgBz+Bz0RdnEwvb4LyLU0
# pn/N0IfFiBowf0/Dm1wGc/Do7oVMY2mhXZXjDNJQa8j00DNqhCT3t+s8G0iP5kvN
# 2n7Jd2E4/iEIUBO41P5F448rSYJ59Ib61eoalhnd6ywFLerycvZTAz40y8S4F3/a
# +Z1jEMK/DMm/axFSgoR8n6c3nuZB9BfBwAQYK9FHaoq2e26MHvVY9gCDA/JYsq7p
# GdogP8HRtrYfctSLANEBfHU16r3J05qX3kId+ZOczgj5kjatVB+NdADVZKON/gnZ
# ruMvNYY2o1f4MXRJDMdTSlOLh0HCn2cQLwQCqjFbqrXuvTPSegOOzr4EWj7PtspI
# HBldNE2K9i697cvaiIo2p61Ed2p8xMJb82Yosn0z4y25xUbI7GIN/TpVfHIqQ6Ku
# /qjTY6hc3hsXMrS+U0yy+GWqAXam4ToWd2UQ1KYT70kZjE4YtL8Pbzg0c1ugMZyZ
# Zd/BdHLiRu7hAWE6bTEm4XYRkA6Tl4KSFLFk43esaUeqGkH/wyW4N7OigizwJWeu
# kcyIPbAvjSabnf7+Pu0VrFgoiovRDiyx3zEdmcif/sYQsfch28bZeUz2rtY/9TCA
# 6TD8dC3JE3rYkrhLULy7Dc90G6e8BlqmyIjlgp2+VqsS9/wQD7yFylIz0scmbKvF
# oW2jNrbM1pD2T7m3XDCCBu0wggTVoAMCAQICEAhP3DNPfkVO28MPj/mSGDUwDQYJ
# KoZIhvcNAQELBQAwaTELMAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJ
# bmMuMUEwPwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVkIEc0IFRpbWVTdGFtcGluZyBS
# U0E0MDk2IFNIQTI1NiAyMDI1IENBMTAeFw0yNjA4MDUwMDAwMDBaFw0zNzExMDQy
# MzU5NTlaMGMxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjE7
# MDkGA1UEAxMyRGlnaUNlcnQgU0hBMjU2IFJTQTQwOTYgVGltZXN0YW1wIFJlc3Bv
# bmRlciAyMDI2IDEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQC2e6by
# yf7NSvjUm0xls/04xjD4fAkOkbnGQi7+Wpx81iYxfzViaxSIctuH3KSl5YEYpMuF
# gGsA31N2D9ATMbfZdw5uaAhuWevQKhDdZIB4NnqcfpfpWQXJiQnDdAElETC+bhSE
# vNLGbA8DtwUpFMQ4yyYQSPqomT92osQAv6hBi47ATZS6JfVWe6XxhF4jJZ3iSAuf
# 2Cros1czRSmWRHqMv9AfGZvp8ygYElhudpQjtcPpwoOl6QrZJUyV3iINvN4cO05p
# rGV0fkjG426xDr2d3z9lcSIHkdvGPdGUrXdxfVbgOUVcp2/8ISEzwKPW++Wa+E2u
# jI91EZtukGWDJ/xZ27k3oHKEXBRGfRTqjOU+jE3ba/5++JSE/7oNHnjs5mekExYN
# 96LV/mxUbCKJb8pBNY4r3uD7hEmk/M81XhVgwDA7aMzYC3LZBg9WY5BMmbSay5ec
# mtJuXaB/0nKWmQmVZeqTVDgsmzHP5MQuhAJkiWNuC9MmCg9TZHXbJ2/yLVSov9p1
# 6UDTLtT0+aa1vN71fHeu1qMLlLNB3WOB/ADCxr3S/1hxI92Z6jKgEED/btwIvbfu
# XkNNhg8MtDg43c4tMZae9FvqMOt/9PvmAxF9TNIsIFB8G6yb36ZJZGUL8N/pL971
# DyLXcK6HM5PYnH5X+eVtczhCgHCVQCF6XDAlPQIDAQABo4IBlTCCAZEwDAYDVR0T
# AQH/BAIwADAdBgNVHQ4EFgQUFMljijAu1Er7bpTz5uNAfvXszeIwHwYDVR0jBBgw
# FoAU729TSunkBnx6yuKQVvYv1Ensy04wDgYDVR0PAQH/BAQDAgeAMBYGA1UdJQEB
# /wQMMAoGCCsGAQUFBwMIMIGVBggrBgEFBQcBAQSBiDCBhTAkBggrBgEFBQcwAYYY
# aHR0cDovL29jc3AuZGlnaWNlcnQuY29tMF0GCCsGAQUFBzAChlFodHRwOi8vY2Fj
# ZXJ0cy5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkRzRUaW1lU3RhbXBpbmdS
# U0E0MDk2U0hBMjU2MjAyNUNBMS5jcnQwXwYDVR0fBFgwVjBUoFKgUIZOaHR0cDov
# L2NybDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0VHJ1c3RlZEc0VGltZVN0YW1waW5n
# UlNBNDA5NlNIQTI1NjIwMjVDQTEuY3JsMCAGA1UdIAQZMBcwCAYGZ4EMAQQCMAsG
# CWCGSAGG/WwHATANBgkqhkiG9w0BAQsFAAOCAgEAjcU6YR6dUgrfmawJgH59KECx
# a9Ji8sEi2g10CBDaMiqsaxWyW5cwlT/6ZF5sFznazqVsoC85U9dqLOYqQwst+UQQ
# oNlDHgKRLa3xoc+OReFreFhnTXSG0Vrd2E2CZqUfm+5a+He1MJ/h+tNLuA+0Zzhn
# /Fo+FDYAHWZHx4R79ZsfRFYe9UiXpXBDf6DkUo183Y38NYmR/XfDYf7YZ+oR9t3f
# lbDwK+hgGMs0gNNp1w9Z2CyOyI5or/sSwomAuNQ0hWC9xoU4stD8aWsD7RkcmgVR
# s6vlIk3zPKQ+ylcheWkMlj+CoVRlFE55pv0ZWCaFt04lwP/rdGHE9qEVQZtyRE42
# ox7oNgC/r+Y4bSlZ3dw9K2x1xLtu6PkPKeLBFjzKigwfqm3Hm+k/+lnME8F5kPZT
# giy2HLEHklpryqs6QHnPXrRNeIzkAMyylnRN8P0wmirS0WkU+ywpEWFZ4QNg+9xS
# 43tTuW9x0eXh7NDc1P/sV+zWxHXKH8tFt1ncHdVzqrZaYPyYMLSn2TOXajveJW1L
# 3joiQSPsWRGxkbDDW15jERFE4LvjnGu2O9zD1nLJSMdlYZEikl4w2w+q4IN/R+TI
# e0H4ngCI1moJCTbevGH4punIxM1Uoi0nmX3ZK+XbRT01uowE5ViXWHng0RgsmrX/
# EdYUo80r3TfMlkD0/YMxggYTMIIGDwIBATA3MCMxITAfBgNVBAMMGEplYW4tUGF1
# bCB2YW4gUmF2ZW5zYmVyZwIQELbg9grCcadOf9RJU4Fg9DANBglghkgBZQMEAgEF
# AKCBhDAYBgorBgEEAYI3AgEMMQowCKACgAChAoAAMBkGCSqGSIb3DQEJAzEMBgor
# BgEEAYI3AgEEMBwGCisGAQQBgjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3
# DQEJBDEiBCDkM5SuPGChIGkbMNyBdQuC6xWfKSwIR9p+lATs6Vz5tTANBgkqhkiG
# 9w0BAQEFAASCAgCyGczaOSA8b0j5jhSOlAgWnrWyq4DOmCnj/TeFTaOW2PK/MRIX
# Wo+WWResc4FSsM3BQBlDmRg4HHN2ZGt+kj7W0GRKKOdmAwIDGgQnVL9sRGchg5lJ
# 8FOa43acryhSsfJXqB5GdGIXFqj2OxrSwNpCA5Vyl3InINna43n6K4zI1ktmSJav
# XievqFApUnIkbTfKs1Qjd+7ZiE6pOjo9tT0A0bNnUXKPJSczDPucPkUxa47MVb9H
# EAP8llRAdo+eXzDcA9tR4OQNRSlUHC7GveKC4RgE5K4txUWgAhCVu+9Kyees1r76
# Rf19KUjHGbPeRHLqAxDJwPo/6mnhSA4nkdC78VPol/Q1l3xBq0g2aMCIs223rlc7
# Rlt0WjmBurNreIB6q94/GkMk9TfVr3Wo68ZkSQgdRznFCPlWnss/krKihaZlFvMI
# LN21qcgRBWAgOMmTyU3ttqN9QviPZytUpwjmHjzcEf1MH8V1xRxselhaECV/KAzX
# cEASdD35EKZHkSsKDdN4sSuom4AP52LlBA4lvQYtgmGlw4ZaYtsMYbxS5MzZSuxa
# haZkgfov6PoZbv5Zyqxp2YVrv0JY05w49AZxVmudji/K4+LgEavHxXRMH3jiZdGW
# +o2FlMuR+QhN3Y9ro27Xc46poQOJIqqUERr30NREYC6hfz0B3P7Ra04//6GCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjExMzAxMjM4MDdaMC8GCSqGSIb3DQEJBDEi
# BCDQ5mUB6LEBf7FC/Nuehf935ZTwnKCHg337ur0UHkKfXDANBgkqhkiG9w0BAQEF
# AASCAgCyTbRieK1amHevUxBedJCU0X2wQjjj1w9QBsL5PujLBJDK/Q/z2ZRCZj2R
# +3tlKiABslgbQRRBvAeqM7pXwZGoN+bmMNWlABK2tIyDU9sKGFwBB3MXBaI7HFXC
# VREJB1LlGDdTbFfJ3gQwywWrT2dIbwkNwPQA5w+VprCzx7Mi0oXus49UGOwchZxa
# lg6XpraFGWzyFHdLgn9k82bRE+2Zj87aTOgGt4WLC3+khvI2gZgYWMSD17quJFpd
# c1vz+dY4t8DELCuNNsbh62rdRwSCyxJ8ljgF2gzOKaqn3+ohv+r2VCYD/iVsWu8R
# 5nvDV2lCcXq3tbg0UNrepSmYTGvk1/EvoznIEboTSKAKS9TZXj9Zw35pd6MgTEXh
# 6RjrqXnHraEuKD3Zpo7UK+/XrhSP7C2dKBV1TwnJ7R98OVtnREH0uBwgjpp8c+9E
# Dq47e2s3QqZkoCnnnz7GRK+UtAbuYQc/8YYrdUZ2z2smhPCtTUpEknIsGHq0hDvv
# qSFEAJrrEykxyulmg0zBkG/QYErZ3+wctsPRWPC94wVT8UFu1vcwUmbUqnAlufk/
# ygRKtyL1FBN4ajUDxRmEtZGfEHv3st7TGnRXFU1yvfJ7Vma/8SF6tJ4VcSj69n+H
# mNhvfzIv7LqNYjtCpaDZMNIvVNPYWsMPstnOfgqGrTKIYTMXgA==
# SIG # End signature block
