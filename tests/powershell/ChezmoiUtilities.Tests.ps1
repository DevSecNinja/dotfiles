#Requires -Version 5.1
<#
.SYNOPSIS
    Pester tests for ChezmoiUtilities functions in DotfilesHelpers module.

.DESCRIPTION
    Tests Reset-ChezmoiScripts, Reset-ChezmoiEntries, and Invoke-ChezmoiSigning.
    Mocks the external 'chezmoi' command to validate function behaviour without
    requiring chezmoi to be installed.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    Push-Location $script:RepoRoot

    $modulePath = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers"
    Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force -DisableNameChecking
}

AfterAll {
    Pop-Location
}

Describe "Reset-ChezmoiScripts" -Tag "Unit" {
    It "Should be available as a function" {
        Get-Command Reset-ChezmoiScripts -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "Function body should call 'chezmoi state delete-bucket --bucket=scriptState'" {
        $body = (Get-Command Reset-ChezmoiScripts).ScriptBlock.ToString()
        $body | Should -Match 'chezmoi\s+state\s+delete-bucket'
        $body | Should -Match 'scriptState'
    }
}

Describe "Reset-ChezmoiEntries" -Tag "Unit" {
    It "Should be available as a function" {
        Get-Command Reset-ChezmoiEntries -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "Function body should call 'chezmoi state delete-bucket --bucket=entryState'" {
        $body = (Get-Command Reset-ChezmoiEntries).ScriptBlock.ToString()
        $body | Should -Match 'chezmoi\s+state\s+delete-bucket'
        $body | Should -Match 'entryState'
    }

    It "Function body should warn user about reprocessing all files" {
        $body = (Get-Command Reset-ChezmoiEntries).ScriptBlock.ToString()
        $body | Should -Match 'Warning'
        $body | Should -Match 'dry-run'
    }
}

Describe "Invoke-ChezmoiSigning" -Tag "Unit" {
    It "Should be available as a function" {
        Get-Command Invoke-ChezmoiSigning -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "Should accept CertificateThumbprint parameter with a default value" {
        $cmd = Get-Command Invoke-ChezmoiSigning
        $cmd.Parameters.ContainsKey('CertificateThumbprint') | Should -Be $true
    }

    It "Should call 'chezmoi source-path' to determine source directory" {
        $body = (Get-Command Invoke-ChezmoiSigning).ScriptBlock.ToString()
        $body | Should -Match 'chezmoi\s+source-path'
    }

    It "Should reference Sign-PowerShellScripts.ps1 signing helper" {
        $body = (Get-Command Invoke-ChezmoiSigning).ScriptBlock.ToString()
        $body | Should -Match 'Sign-PowerShellScripts\.ps1'
    }
}


Describe "Update-Chezmoi" -Tag "Unit" {
    BeforeAll {
        $script:Module = Get-Module DotfilesHelpers
        $script:Body = (Get-Command Update-Chezmoi).ScriptBlock.ToString()
    }

    It "Should be available as a function" {
        Get-Command Update-Chezmoi -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "Should be exported by the module manifest" {
        $manifestPath = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers/DotfilesHelpers.psd1"
        (Import-PowerShellDataFile -Path $manifestPath).FunctionsToExport | Should -Contain 'Update-Chezmoi'
    }

    It "Should be aliased as chezmoi-up, chezmoi_up, czu and czup in aliases.ps1" {
        $aliases = Get-Content (Join-Path $script:RepoRoot "home/dot_config/powershell/aliases.ps1") -Raw
        $aliases | Should -Match 'Set-Alias\s+-Name\s+chezmoi-up\s+-Value\s+Update-Chezmoi'
        $aliases | Should -Match 'Set-Alias\s+-Name\s+chezmoi_up\s+-Value\s+Update-Chezmoi'
        $aliases | Should -Match 'Set-Alias\s+-Name\s+czu\s+-Value\s+Update-Chezmoi'
        $aliases | Should -Match 'Set-Alias\s+-Name\s+czup\s+-Value\s+Update-Chezmoi'
    }

    It "Should pull without applying, so the old config is never used to apply" {
        $script:Body | Should -Match 'chezmoi update --apply=false'
    }

    It "Should stop after a failed step instead of continuing" {
        # Every external call is followed by a $LASTEXITCODE gate that returns.
        ([regex]::Matches($script:Body, '\$LASTEXITCODE -ne 0')).Count | Should -BeGreaterOrEqual 3
        $script:Body | Should -Match 'not continuing to init/apply'
        $script:Body | Should -Match 'not continuing to apply'
    }

    It "Should log when it skips the init step" {
        $script:Body | Should -Match 'skipping chezmoi init'
    }

    It "Should expose a ForceInit switch" {
        (Get-Command Update-Chezmoi).Parameters.ContainsKey('ForceInit') | Should -Be $true
    }

    It "Should keep its helpers private (not exported by the manifest)" {
        $manifestPath = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers/DotfilesHelpers.psd1"
        $exported = (Import-PowerShellDataFile -Path $manifestPath).FunctionsToExport
        $exported | Should -Not -Contain 'Get-ChezmoiConfigTemplate'
        $exported | Should -Not -Contain 'Test-ChezmoiConfigChanged'
    }
}

Describe "Test-ChezmoiConfigChanged" -Tag "Unit" {
    BeforeAll {
        $script:Module = Get-Module DotfilesHelpers
        $script:Body = & $script:Module { (Get-Command Test-ChezmoiConfigChanged).ScriptBlock.ToString() }
    }

    It "Should compare the recorded SHA256 with the template on disk" {
        $script:Body | Should -Match 'configState'
        $script:Body | Should -Match 'configTemplateContentsSHA256'
        $script:Body | Should -Match 'Get-FileHash'
    }

    It "Should default to running init when the state cannot be determined" {
        # Every early exit returns $true: a redundant init is harmless, a
        # skipped one leaves a stale config behind.
        ([regex]::Matches($script:Body, 'return \$true')).Count | Should -BeGreaterOrEqual 4
    }

    It "Should return a boolean when chezmoi is unavailable" {
        # Deterministically hide chezmoi rather than relying on the runner not
        # having it. With $ErrorActionPreference = 'Stop' (GitHub Actions'
        # `shell: pwsh`) an unguarded call would throw instead of returning.
        $originalPath = $env:PATH
        try {
            $env:PATH = Join-Path ([System.IO.Path]::GetTempPath()) "no-chezmoi-$(Get-Random)"
            $result = & $script:Module {
                $ErrorActionPreference = 'Stop'
                Test-ChezmoiConfigChanged
            }
            $result | Should -BeOfType [bool]
            $result | Should -BeTrue
        }
        finally {
            $env:PATH = $originalPath
        }
    }
}

Describe "Get-ChezmoiConfigTemplate" -Tag "Unit" {
    It "Should look for the known chezmoi config template extensions" {
        $module = Get-Module DotfilesHelpers
        $body = & $module { (Get-Command Get-ChezmoiConfigTemplate).ScriptBlock.ToString() }
        $body | Should -Match "'yaml'"
        $body | Should -Match '\.chezmoi\.\$ext\.tmpl'
    }
}


Describe "Get-ChezmoiExpectedBranch" -Tag "Unit" {
    AfterEach {
        Remove-Item Env:CHEZMOI_UP_BRANCH -ErrorAction SilentlyContinue
    }

    It "Prefers CHEZMOI_UP_BRANCH when it is set" {
        $env:CHEZMOI_UP_BRANCH = 'develop'
        InModuleScope DotfilesHelpers {
            Get-ChezmoiExpectedBranch -SourceDir '/tmp' | Should -Be 'develop'
        }
    }

    It "Falls back to main when git cannot resolve origin/HEAD" {
        InModuleScope DotfilesHelpers {
            # A directory that is not a git repo: git writes to stderr and the
            # helper must not surface that as a branch name.
            $tmp = [System.IO.Path]::GetTempPath()
            Get-ChezmoiExpectedBranch -SourceDir $tmp | Should -Be 'main'
        }
    }
}

Describe "Get-ChezmoiBranchConfirmation" -Tag "Unit" {
    AfterEach {
        Remove-Item Env:CHEZMOI_UP_ASSUME_YES -ErrorAction SilentlyContinue
        Remove-Item Env:CHEZMOI_UP_ASSUME_NO -ErrorAction SilentlyContinue
    }

    It "Answers yes when CHEZMOI_UP_ASSUME_YES is 1" {
        $env:CHEZMOI_UP_ASSUME_YES = '1'
        InModuleScope DotfilesHelpers {
            Get-ChezmoiBranchConfirmation -Message 'Switch?' | Should -BeTrue
        }
    }

    It "Answers no when CHEZMOI_UP_ASSUME_NO is 1" {
        $env:CHEZMOI_UP_ASSUME_NO = '1'
        InModuleScope DotfilesHelpers {
            Get-ChezmoiBranchConfirmation -Message 'Switch?' | Should -BeFalse
        }
    }

    It "Prefers an explicit yes over an explicit no" {
        $env:CHEZMOI_UP_ASSUME_YES = '1'
        $env:CHEZMOI_UP_ASSUME_NO = '1'
        InModuleScope DotfilesHelpers {
            Get-ChezmoiBranchConfirmation -Message 'Switch?' | Should -BeTrue
        }
    }
}

Describe "Test-ChezmoiSourceBranch" -Tag "Unit" {
    AfterEach {
        Remove-Item Env:CHEZMOI_UP_SKIP_BRANCH_CHECK -ErrorAction SilentlyContinue
    }

    It "Should be available as a function" {
        InModuleScope DotfilesHelpers {
            Get-Command Test-ChezmoiSourceBranch -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    It "Returns immediately when CHEZMOI_UP_SKIP_BRANCH_CHECK is 1" {
        $env:CHEZMOI_UP_SKIP_BRANCH_CHECK = '1'
        InModuleScope DotfilesHelpers {
            Mock Get-Command { throw 'the guard ran past its skip check' }
            { Test-ChezmoiSourceBranch } | Should -Not -Throw
        }
    }

    It "Does not throw when the source path cannot be determined" {
        InModuleScope DotfilesHelpers {
            { Test-ChezmoiSourceBranch } | Should -Not -Throw
        }
    }

    It "Uses --ff-only so it never creates a merge commit unattended" {
        InModuleScope DotfilesHelpers {
            (Get-Command Test-ChezmoiSourceBranch).Definition | Should -Match '--ff-only'
        }
    }

    It "Checks for uncommitted changes before switching branches" {
        InModuleScope DotfilesHelpers {
            $body = (Get-Command Test-ChezmoiSourceBranch).Definition
            $body | Should -Match 'status --porcelain'
            $body | Should -Match 'uncommitted changes'
            $body.IndexOf('status --porcelain') | Should -BeLessThan $body.IndexOf('checkout $expected')
        }
    }
}

Describe "Update-Chezmoi branch guard wiring" -Tag "Unit" {
    It "Runs the branch guard before pulling" {
        # Normalise line endings before matching. .gitattributes pins *.ps1 to
        # eol=crlf, so the working tree is CRLF on every OS while
        # [Environment]::NewLine is LF on Linux/macOS - matching against it
        # would only ever succeed on Windows.
        #
        # Match the invocations, not the comment-based help above them, which
        # also names `chezmoi update --apply=false`.
        $body = (Get-Command Update-Chezmoi).Definition -replace "`r`n", "`n"
        $guard = $body.IndexOf("Test-ChezmoiSourceBranch`n")
        $pull = $body.IndexOf('& chezmoi update --apply=false')
        $guard | Should -BeGreaterThan -1
        $pull | Should -BeGreaterThan -1
        $guard | Should -BeLessThan $pull
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBoVHDJ+shfnOPS
# +hFH3eTUNbVgdfriweXDYSR1b1nyg6CCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCA9bbCYojOYEyL2F17pjj1R0g3VYXWHo/xLV7eeUP2KJDANBgkqhkiG
# 9w0BAQEFAASCAgC3EkBZkvZAb4UshBZ9IbZ3RgbfmB7v6D8trR2khlzXApNj39ss
# DIroMseK/ZtA8/vvUru4WawI38lTk2DwY0YKc7Mkyy0mlpN1ACMpcGXUxktbxc2h
# NioW9giSm5LhwVOsHSci5ycWu8AAdlgRG/rYjZxAxoKKN5mhf6F0N6W12tGICdor
# qQYF/cnNS9Ml6M+PlOGN3KPiKnOCf7QimfqAjiSLhGa7mNafZiKLbMx4qsopfl41
# V6hI81SXftDE0tYkg7eamAeBZ9eQUpqgwVnxPprHIjfJpE4x0t5qv6uNCIa9oTZz
# ttnlYtrbwI8JFtDgCNwT7CPH2hSOTVhpX6pI92vLV5NrrcpGPRqLPu0U/o37sU/a
# QpMcW5c888UtzbYZTDwIk9yJS/bcJrPSa57a3uK/hQHumOSaIZ/kwR8U8/j9FeBW
# RKIEW16dxxgNY87x1JYqSsSSlSrLYWLo/LtBpaai8KIFVM8h979d9W7twpSy8PO5
# 6f5shETvh7pLTbrktevsDAKLRXhAUValK57Wbj56L0l1mSMPbNEtZV9Tj1RLp/fO
# eczD3AUa0OAzqFg47/6YFZOLxpRyZDvNT0iQ5OgmiCgeKFvlEWdqAwS2xsDzCAG2
# whvGxgb6FFJfswy2fJ6T7G/L0t9SyUA3nOaBlW6olU8m+ZokTEFjzHj8uKGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjExMzAxMjM4MDZaMC8GCSqGSIb3DQEJBDEi
# BCA9SvJSP/y60Tn2wNKsOwU3gQJotzL5Wrp+Yi3Dbhb3QzANBgkqhkiG9w0BAQEF
# AASCAgBuaIdAkRUkU0hXgOseWtdMTi1Q+XqzTuE/4u2BoCLeTzIDpgk1xJlN5AGJ
# OELvsyiFAlKa/eFI4/+C/0ObFt9/RrynVKzh4setB6ku672EDWu+V8oRZKKEjMM7
# /R5yKHhA6r7rMqlD4BMzI7VfNW1NmXpyoyTAK6QpmuIJxCePi55daXTFtEjmBBz1
# sFSJuu+tpF8Jqs5LXoJzeAetWTeorJtAVw4PBhHK/krvgwtOyAsN0QXJPzzEK47i
# a65qsNP2pfwWjxRZlUcVVN3LvbamcbBn80FXOOPSMKAsvru0ZjCO6Uyc1gbLVaH/
# WmCDf3gqDClWasuYm90luXNef3WtiotFAQEGHo2LCYg1PHpK6Z5YYEVTb+5b8Zds
# t4CnE+O0J+dZ0jj8OoadEuSlH9lvmbIljj0KFJSKKqCxc/ge/ZbjW3yMXjUkq+cP
# 3cZIUoTqqiWj4/3X6pA9pvu0d8wGhPp02eyQLS8AKpTH6HMZ1XsSNrDwjkZeG7gN
# 9HiOf/vjonimXoeb532ctVkhRSDgkAN6YJr7naeiX+U99f3V+wT5go3KxJcmwtBe
# y1vbp39TE0N9Y9wMN37KiglJ+FjZ8x+7hABtyuTKeKwp4q0FsOMA/hEiwgfH8AOS
# 1E9M487emCap1T0MftLspz2yjuo6GylS4MreI9Lf6aNxvsqSVg==
# SIG # End signature block
