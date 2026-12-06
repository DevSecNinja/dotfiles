#Requires -Version 5.1

BeforeAll {
    $repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $repo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\DevDrive.ps1')
    . (Join-Path $repo 'home\dot_config\powershell\modules\DotfilesHelpers\Public\PackageCache.ps1')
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
