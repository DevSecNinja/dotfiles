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

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCAZ8+L5prpD3YhG
# lIuAww7u1w3ArXsq46SOUSWO+Q16BqCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCCxw/OtP4qz9ysmxVaRsHHsAaCyGZVvxBS/6Xtz2gayODANBgkqhkiG
# 9w0BAQEFAASCAgAgnvIsBc0FXKU/sLimoLvjuo7TSiRgfdXJ1bra2lWUBqtVdroM
# ClL1FPXUEnFoi4pD/gG9KfIWWZSElgF91UTPfFTP7VBiHOX4m+rKRvPLlV6WvT0F
# TVcNZsgMBQNkpbCPLS80y5+tGax380YOYqCtuYR+KkOpRcE4ExZlv2sFyAWFKA8M
# T4UEd/R57EMR51xw4HvPcc1BwhaCBER1KzZSXeY02rxRC3H28aK1VuAZ+9VVsgpg
# ym7r4dtqF94WKKBVOaPgVb1uKr1YcBXFQMilIzG23KuR3QWjBIF5kE+pFE4ir3uu
# lKdGIR+UJ/w6a31OURW07wp26f0z4E637olTHPTbelvEy/BKSUb0RF+K/a2PPMCb
# cn/8PIVHEoTxygSoE+cHl0qMKWvons0m1WYvUlstet5d00SEuYhyqGChyBW8CTbm
# LpAIU6KzGac7VfNiOgCBPV6MqimIbqqQybxqFhHT2ydDTnjG0sBEo6meqRkZQiBM
# vkoj6MaDnKYCd78VSh8fvtHeEcw2rUvZRBk3UIACZ/WLfqYNwd/nd/oVYRGjr8sf
# je1OreypgEMgeZfLGNyzvq+H77gBSohfBruFzQJ9/8w+JVV6mgnPbWj0Ee268bEe
# +Ve4sOyDNFscFt/BTpqbS7iVfw5jDLXRqKjYKS3S0XN3UOaEsYtfwAXBjKGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMDgxMzM0MTNaMC8GCSqGSIb3DQEJBDEi
# BCBFY+ZIedLaL3/CR4omcMFkBEtJwfjRV/XaJfjytpTTEDANBgkqhkiG9w0BAQEF
# AASCAgCbryZ3GI8kcZR2esPWL1fhD29k4uyJa/+seI3yIpqVh9SOaor268yn0fhB
# 3diPXTTQrxdRDBVXWygFsUeg8Yjnmi2bRr8r0AxcYzNmsClVZ5ubYNUudP5LPnr+
# z7BPmiiYn4tU5tet0QyjSqAXDj2vjbfgYqUY/dJAhTzEA9Q8vHo6CH9CPnl4RMNl
# shQmPO9GQ4CFMeMKP+AcgIpjnCJzPIj11KaHsVCANP34i+GusP3fNlIxjWwcYOVf
# CcZjJzXyZ8TJs/BSHCw3+73sZz5+OgFFeRg/7JYo/3/xqSSHTQRej0Jv2wFT+P9S
# 63kPiKmxuwImGfQmUO9/IveyZf7S1NWtGnZkcnOw2wv7Yza/tqT8/Qv+k9guvw/G
# BDrHN9cb0ERC0+tgvNCDIvR9yj3xmk63XB/qi9lUSbYco08RIqFCZhH8UJBnWAYy
# T4k6bhMI09E4Ci50yuhAOwotNarrnkAEIJxqWaXvfIAvl5B+rNwJZlb8j/qyoL0G
# 8xpz3xGQ85b+XcnKX9VhkgiavIOa+LfH36nnbSSzif+Wp8bpIzwESqTKW+ghKhzj
# twJ90PV9i/Jzg+rUCIGexR6ne3eV3H3VW999plmBgmuXwvKFnFhKnaeXpSwXI5AO
# N1E5g8EsLXas5lxnuTTRbquOcBy8MLx6lMiqHosYrPOabPjCuQ==
# SIG # End signature block
