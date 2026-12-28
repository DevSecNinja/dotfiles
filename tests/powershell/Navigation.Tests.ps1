#Requires -Version 5.1
<#
.SYNOPSIS
    Pester tests for Navigation functions in the DotfilesHelpers module.

.DESCRIPTION
    Tests Set-LocationUp and Set-LocationUpUp - they should change the current
    working directory up one or two levels respectively.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    Push-Location $script:RepoRoot

    $modulePath = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers"
    Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force -DisableNameChecking

    $tmpRoot = if ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestRoot = New-Item -ItemType Directory -Path (Join-Path $tmpRoot "navigation-tests-$(Get-Random)") -Force
    $script:TestNested = New-Item -ItemType Directory -Path (Join-Path $script:TestRoot.FullName "level1/level2") -Force
}

AfterAll {
    Pop-Location
    if (Test-Path $script:TestRoot) {
        Remove-Item -Recurse -Force $script:TestRoot.FullName -ErrorAction SilentlyContinue
    }
}

Describe "Set-LocationUp Function" -Tag "Unit" {
    It "Should be available as a function" {
        Get-Command Set-LocationUp -CommandType Function -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "Should change to the parent directory" {
        $start = $script:TestNested.FullName
        $expected = (Resolve-Path (Join-Path $start '..')).Path

        $original = Get-Location
        try {
            Set-Location $start
            Set-LocationUp
            (Get-Location).Path | Should -Be $expected
        }
        finally {
            Set-Location $original
        }
    }
}

Describe "Set-LocationUpUp Function" -Tag "Unit" {
    It "Should be available as a function" {
        Get-Command Set-LocationUpUp -CommandType Function -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It "Should change two directories up" {
        $start = $script:TestNested.FullName
        $expected = (Resolve-Path (Join-Path $start '../..')).Path

        $original = Get-Location
        try {
            Set-Location $start
            Set-LocationUpUp
            (Get-Location).Path | Should -Be $expected
        }
        finally {
            Set-Location $original
        }
    }
}
Describe "Set-LocationWorktree (cdwt)" -Tag "Unit" {
    BeforeAll {
        $script:SavedRoots = $env:CDWT_ROOTS
        $script:SavedFzf = $env:CDWT_FZF
        $env:CDWT_FZF = '0'

        # An inherited GIT_DIR (e.g. from a git hook) would send the fixture
        # commands to another repository.
        $script:SavedGitEnv = @{}
        foreach ($name in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE') {
            $script:SavedGitEnv[$name] = [Environment]::GetEnvironmentVariable($name)
            Remove-Item -Path "Env:\$name" -ErrorAction SilentlyContinue
        }

        $git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
        function Invoke-TestGit { & $git -c commit.gpgsign=false -c user.name=Test -c user.email=test@example.com @args 2>&1 | Out-Null }

        $base = Join-Path $script:TestRoot.FullName 'cdwt'
        $projects = Join-Path $base 'projects'
        New-Item -ItemType Directory -Path (Join-Path $projects 'alpha'), (Join-Path $projects 'beta'), (Join-Path $projects 'notarepo') -Force | Out-Null
        foreach ($repo in 'alpha', 'beta') {
            Invoke-TestGit init -q -b main (Join-Path $projects $repo)
            Invoke-TestGit -C (Join-Path $projects $repo) commit -q --allow-empty -m init
        }

        # Derive the roots from git's own view of the repo so short (8.3) temp
        # paths on CI cannot make the folder scan and git disagree.
        $projects = Split-Path (& $git -C (Join-Path $projects 'alpha') rev-parse --show-toplevel).Replace('/', [System.IO.Path]::DirectorySeparatorChar) -Parent
        $base = Split-Path $projects -Parent
        $worktrees = Join-Path $base 'worktrees'
        $alpha = Join-Path $projects 'alpha'
        Invoke-TestGit -C $alpha worktree add -q -b feature-one-long (Join-Path $worktrees 'alpha/folder-one')
        Invoke-TestGit -C $alpha worktree add -q -b topic-x (Join-Path $worktrees 'alpha/shared-a')
        Invoke-TestGit -C $alpha worktree add -q -b topic-y (Join-Path $worktrees 'alpha/shared-b')
        Invoke-TestGit -C (Join-Path $projects 'beta') worktree add -q -b beta-extra (Join-Path $worktrees 'beta-extra')

        $script:Cdwt = @{
            FolderOne = (Join-Path $worktrees 'alpha/folder-one')
            Beta      = (Join-Path $projects 'beta')
            BetaExtra = (Join-Path $worktrees 'beta-extra')
            Worktrees = $worktrees
        }
        $sep = [System.IO.Path]::PathSeparator
        $env:CDWT_ROOTS = "$projects$sep$worktrees$sep$(Join-Path $base 'missing')"
    }

    AfterAll {
        $env:CDWT_ROOTS = $script:SavedRoots
        $env:CDWT_FZF = $script:SavedFzf
        foreach ($name in $script:SavedGitEnv.Keys) {
            if ($null -ne $script:SavedGitEnv[$name]) {
                Set-Item -Path "Env:\$name" -Value $script:SavedGitEnv[$name]
            }
        }
    }

    BeforeEach { $script:Before = Get-Location }
    AfterEach { Set-Location $script:Before }

    It "Should resolve <Case>" -ForEach @(
        @{ Case = 'an exact folder name'; Query = 'folder-one'; Target = 'FolderOne' }
        @{ Case = 'an exact branch name whose folder differs'; Query = 'feature-one-long'; Target = 'FolderOne' }
        @{ Case = 'a unique branch prefix'; Query = 'FEATURE-one'; Target = 'FolderOne' }
        @{ Case = 'a unique substring'; Query = 'one-lo'; Target = 'FolderOne' }
        @{ Case = 'an exact match over a prefix match'; Query = 'beta'; Target = 'Beta' }
    ) {
        Set-LocationWorktree $Query -ErrorAction Stop
        (Get-Location).Path | Should -Be $script:Cdwt[$Target]
    }

    It "Should list the candidates and stay put when several checkouts match" {
        { Set-LocationWorktree 'topic' -ErrorAction Stop } | Should -Throw -ExpectedMessage "*matches 2 checkouts*shared-a*shared-b*"
        (Get-Location).Path | Should -Be $script:Before.Path
    }

    It "Should fail when nothing matches" {
        { Set-LocationWorktree 'does-not-exist' -ErrorAction Stop } | Should -Throw -ExpectedMessage "*no worktree or repository matches*"
    }

    It "Should resolve branches when the roots hold only linked worktrees" {
        $saved = $env:CDWT_ROOTS
        try {
            $env:CDWT_ROOTS = $script:Cdwt.Worktrees
            Set-LocationWorktree 'feature-one-long' -ErrorAction Stop
            (Get-Location).Path | Should -Be $script:Cdwt.FolderOne
        }
        finally {
            $env:CDWT_ROOTS = $saved
        }
    }

    It "Get-ProjectWorktree should list checkouts with branches and skip non-repos" {
        $entries = Get-ProjectWorktree
        $entries.Name | Should -Be @('alpha', 'beta', 'beta-extra', 'folder-one', 'shared-a', 'shared-b')
        ($entries | Where-Object Name -EQ 'folder-one').Branch | Should -Be 'feature-one-long'
    }

    It "Should tab-complete folder and branch names" {
        $module = Get-Module DotfilesHelpers
        $names = & $module { param($w) $script:CdwtNameCache = $null; Get-CdwtCompletion $w } 'topic'
        $names.CompletionText | Should -Be @('topic-x', 'topic-y')
    }

    It "Should quote completions that are not plain words, also after an opening quote" {
        $extra = Join-Path (Split-Path $script:Cdwt.Worktrees -Parent) 'extra'
        New-Item -ItemType Directory -Path (Join-Path $extra "it's here/.git") -Force | Out-Null
        $saved = $env:CDWT_ROOTS
        try {
            $env:CDWT_ROOTS = $extra
            $module = Get-Module DotfilesHelpers
            foreach ($word in "it", "'it") {
                $result = & $module { param($w) $script:CdwtNameCache = $null; Get-CdwtCompletion $w } $word
                $result.CompletionText | Should -Be "'it''s here'"
                $result.ListItemText | Should -Be "it's here"
            }
        }
        finally {
            $env:CDWT_ROOTS = $saved
        }
    }

    It "Should ignore an inherited GIT_DIR and resolve relative roots" {
        $savedRoots = $env:CDWT_ROOTS
        $savedGitDir = $env:GIT_DIR
        try {
            $env:GIT_DIR = $script:TestRoot.FullName
            Set-Location (Split-Path $script:Cdwt.Worktrees -Parent)
            $env:CDWT_ROOTS = 'worktrees'
            Set-LocationWorktree 'feature-one-long' -ErrorAction Stop
            (Get-Location).Path | Should -Be $script:Cdwt.FolderOne
        }
        finally {
            $env:CDWT_ROOTS = $savedRoots
            $env:GIT_DIR = $savedGitDir
        }
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCD5vWsCEk2+zZsq
# nN7ddVLh2UppKoIBNiEFf8wMJFTZqqCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCBBJAjigujCcF4eBuEYUVwTXUz9Ln1TQj7rLkyBA5OyNzANBgkqhkiG
# 9w0BAQEFAASCAgAQST3Az4sX4LCs98okda533sMb/xvpgDpLZDO8A8t36W5NoiP3
# YI0Uf2doKwJ84bUcD+uGcK6PlupiwKbF8A3pJGtOwXpwHDUMBD6MCIGQxovSYIFB
# J5eQAAbCIj8eMC06oXAv2nYARJowj1qGda4AQatuiVzp+q0/KRntO8LmwZ51q0gJ
# yw7no+eYVw18JDCR1ghn6QkDyzMacNQ5nkiQ9xAFIq5NUrDA9YSTU/82GwouDT1d
# k4uewTAwJ5Qgg0V1O5aLst6LcYk0Wh365tEjEiYza2jN29NDrc8NAvwJMsdHag5J
# LlWbJLyY04Pt9de93SdaK4rkA78Su303Kqk/VPyLf4KQdmwltvlCp3EsJjqVz5BR
# vsHR85lzZFFhd8agOzLCPxWASLGSxFrX6+qJ/1voopiM6An63hI84+ygIsxRD8bD
# E3xdnaitVCXEVAgFCbhwwGWPkViDR1rYw6JkX/6Wfjz6SFA/xZKlEK4XDBmznUcn
# /BY33LfPwhwbUU8RXpIIaaJFEIPewAT9YyQ1kQJP9aqAyysXz6ZrsVZ3yY/HRzOw
# IdvVSP2WhaKyD453a0ql6K+R1AL7y9SbVvlJKzSnZkwUP0SCLFGyEJEXzW4/02Fy
# MV/hlPgc7wBRf0zAiI9nRk1kErBPFMECHkf38FiXC2wlO25zACCSwQSevaGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMjgxMTU4MTNaMC8GCSqGSIb3DQEJBDEi
# BCAlf35w2UCneD3usk6QPu4bJ5//iVOtMfGp55rBoQuDnDANBgkqhkiG9w0BAQEF
# AASCAgCVcb4qBwPHXrVWOtJlxdqY6/q+criXu83HjoMGNc/GwxiFgKHXNlMcoF5B
# eRLLuB9m/BIncB6MaPuncH8977g/bm4oGv5NjxyOGoV6EuncE4p7g7DI10fR7Yhd
# 7Wqa2ZOfTR7pSWSquXUhVKmKLtbCUuM0vdP1EnFFzWYydL/CC4SNlNgTE3r65m4y
# 1J/P9ahEMluzch0+4pvWGZrwA9JYWHHLwfGyFPBDhI9Wf5zIwOlcynBUZBqkAap3
# HJL8LEvoxi6tVfv1zkjgtbz/mDNezvtDzZ1hiOIPpE+V1tq3fCFKuDlhx3pBE/iR
# BKEn8OuCAuVeIIGCRmdj2CEAV1Mqm+eIXpFHfvBWuExlqevEYTpnFxhaF8OvRlfe
# qBH0gCSNs6GCIT4kHbBguOU7i0mX628SHHE6vAEca2uZkFtF+Bv6LlckZzPx+Lz8
# 435JS0O5ZXSiaQBFKHioPk7Ytm7BmIm6jQLrI17F4LNBQ3GPznh7UHBJ0+IzHNyr
# ps082drICVvcyMvZ0MFp3CQxhjb8RzT6HN1v48Sqci9mPuwDpT0h+6Yvt3MTlOaB
# lIKY9ix74BMSK5v92LuFhx4usVgo9Ovz3giqDx8LgkNrYGwSrMt5jcpMKHN7cc/F
# DiKTCeEyucHFu+uuSYj3mTwEdSJxEtzS7T12KBQoW8zDAub0ww==
# SIG # End signature block
