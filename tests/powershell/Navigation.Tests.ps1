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

    It "Should list and query each repository once when roots overlap" {
        $saved = $env:CDWT_ROOTS
        try {
            $projects = Split-Path $script:Cdwt.Beta -Parent
            $sep = [System.IO.Path]::PathSeparator
            # projects twice, plus their parent, which reaches projects\alpha too.
            $env:CDWT_ROOTS = "$projects$sep$projects$sep$(Split-Path $projects -Parent)"
            $module = Get-Module DotfilesHelpers
            $targets = @(& $module { Get-CdwtGitTarget @(Get-CdwtFolderEntry) })
            $targets | Should -Be @((Join-Path $projects 'alpha'), (Join-Path $projects 'beta'))

            $paths = @(Get-ProjectWorktree).Path
            $paths.Count | Should -Be @($paths | Sort-Object -Unique).Count

            Set-LocationWorktree 'alpha' -ErrorAction Stop
            (Get-Location).Path | Should -Be (Join-Path $projects 'alpha')
        }
        finally {
            $env:CDWT_ROOTS = $saved
        }
    }

    It "Should match the fzf query literally and keep extended search without one" {
        $module = Get-Module DotfilesHelpers
        $entry = [pscustomobject]@{ Name = "it's^`$!|"; Branch = ''; Path = 'X:\its' }
        $savedFzf = ${function:global:fzf}
        function global:fzf { $global:CdwtFzfArgs = $args; @($input)[0] }
        try {
            $path = & $module { param($e) Select-CdwtWithFzf @($e) "it's^`$!|" } $entry
            $path | Should -Be 'X:\its'
            $global:CdwtFzfArgs | Should -Contain '--no-extended'
            $global:CdwtFzfArgs | Should -Contain "--query=it's^`$!|"

            $null = & $module { param($e) Select-CdwtWithFzf @($e) '' } $entry
            $global:CdwtFzfArgs | Should -Not -Contain '--no-extended'
        }
        finally {
            if ($savedFzf) { ${function:global:fzf} = $savedFzf }
            else { Remove-Item Function:\fzf -ErrorAction SilentlyContinue }
            Remove-Variable CdwtFzfArgs -Scope Global -ErrorAction SilentlyContinue
        }
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCA3TdDYuhO+BnRQ
# 1RDQ/FEAaJFekk2UmRd4JaJJp8BGyKCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# oW2jNrbM1pD2T7m3XDCCBu0wggTVoAMCAQICEAqA7xhLjfEFgtHEdqeVdGgwDQYJ
# KoZIhvcNAQELBQAwaTELMAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJ
# bmMuMUEwPwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVkIEc0IFRpbWVTdGFtcGluZyBS
# U0E0MDk2IFNIQTI1NiAyMDI1IENBMTAeFw0yNTA2MDQwMDAwMDBaFw0zNjA5MDMy
# MzU5NTlaMGMxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjE7
# MDkGA1UEAxMyRGlnaUNlcnQgU0hBMjU2IFJTQTQwOTYgVGltZXN0YW1wIFJlc3Bv
# bmRlciAyMDI1IDEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQDQRqwt
# Esae0OquYFazK1e6b1H/hnAKAd/KN8wZQjBjMqiZ3xTWcfsLwOvRxUwXcGx8AUjn
# i6bz52fGTfr6PHRNv6T7zsf1Y/E3IU8kgNkeECqVQ+3bzWYesFtkepErvUSbf+EI
# YLkrLKd6qJnuzK8Vcn0DvbDMemQFoxQ2Dsw4vEjoT1FpS54dNApZfKY61HAldytx
# NM89PZXUP/5wWWURK+IfxiOg8W9lKMqzdIo7VA1R0V3Zp3DjjANwqAf4lEkTlCDQ
# 0/fKJLKLkzGBTpx6EYevvOi7XOc4zyh1uSqgr6UnbksIcFJqLbkIXIPbcNmA98Os
# kkkrvt6lPAw/p4oDSRZreiwB7x9ykrjS6GS3NR39iTTFS+ENTqW8m6THuOmHHjQN
# C3zbJ6nJ6SXiLSvw4Smz8U07hqF+8CTXaETkVWz0dVVZw7knh1WZXOLHgDvundrA
# tuvz0D3T+dYaNcwafsVCGZKUhQPL1naFKBy1p6llN3QgshRta6Eq4B40h5avMcpi
# 54wm0i2ePZD5pPIssoszQyF4//3DoK2O65Uck5Wggn8O2klETsJ7u8xEehGifgJY
# i+6I03UuT1j7FnrqVrOzaQoVJOeeStPeldYRNMmSF3voIgMFtNGh86w3ISHNm0Ia
# adCKCkUe2LnwJKa8TIlwCUNVwppwn4D3/Pt5pwIDAQABo4IBlTCCAZEwDAYDVR0T
# AQH/BAIwADAdBgNVHQ4EFgQU5Dv88jHt/f3X85FxYxlQQ89hjOgwHwYDVR0jBBgw
# FoAU729TSunkBnx6yuKQVvYv1Ensy04wDgYDVR0PAQH/BAQDAgeAMBYGA1UdJQEB
# /wQMMAoGCCsGAQUFBwMIMIGVBggrBgEFBQcBAQSBiDCBhTAkBggrBgEFBQcwAYYY
# aHR0cDovL29jc3AuZGlnaWNlcnQuY29tMF0GCCsGAQUFBzAChlFodHRwOi8vY2Fj
# ZXJ0cy5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkRzRUaW1lU3RhbXBpbmdS
# U0E0MDk2U0hBMjU2MjAyNUNBMS5jcnQwXwYDVR0fBFgwVjBUoFKgUIZOaHR0cDov
# L2NybDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0VHJ1c3RlZEc0VGltZVN0YW1waW5n
# UlNBNDA5NlNIQTI1NjIwMjVDQTEuY3JsMCAGA1UdIAQZMBcwCAYGZ4EMAQQCMAsG
# CWCGSAGG/WwHATANBgkqhkiG9w0BAQsFAAOCAgEAZSqt8RwnBLmuYEHs0QhEnmNA
# ciH45PYiT9s1i6UKtW+FERp8FgXRGQ/YAavXzWjZhY+hIfP2JkQ38U+wtJPBVBaj
# YfrbIYG+Dui4I4PCvHpQuPqFgqp1PzC/ZRX4pvP/ciZmUnthfAEP1HShTrY+2DE5
# qjzvZs7JIIgt0GCFD9ktx0LxxtRQ7vllKluHWiKk6FxRPyUPxAAYH2Vy1lNM4kze
# kd8oEARzFAWgeW3az2xejEWLNN4eKGxDJ8WDl/FQUSntbjZ80FU3i54tpx5F/0Kr
# 15zW/mJAxZMVBrTE2oi0fcI8VMbtoRAmaaslNXdCG1+lqvP4FbrQ6IwSBXkZagHL
# hFU9HCrG/syTRLLhAezu/3Lr00GrJzPQFnCEH1Y58678IgmfORBPC1JKkYaEt2Od
# Dh4GmO0/5cHelAK2/gTlQJINqDr6JfwyYHXSd+V08X1JUPvB4ILfJdmL+66Gp3CS
# BXG6IwXMZUXBhtCyIaehr0XkBoDIGMUG1dUtwq1qmcwbdUfcSYCn+OwncVUXf53V
# JUNOaMWMts0VlRYxe5nK+At+DI96HAlXHAL5SlfYxJ7La54i71McVWRP66bW+yER
# NpbJCjyCYG2j+bdpxo/1Cy4uPcU3AWVPGrbn5PhDBf3Froguzzhk++ami+r3Qrx5
# bIbY3TVzgiFI7Gq3zWcxggYTMIIGDwIBATA3MCMxITAfBgNVBAMMGEplYW4tUGF1
# bCB2YW4gUmF2ZW5zYmVyZwIQELbg9grCcadOf9RJU4Fg9DANBglghkgBZQMEAgEF
# AKCBhDAYBgorBgEEAYI3AgEMMQowCKACgAChAoAAMBkGCSqGSIb3DQEJAzEMBgor
# BgEEAYI3AgEEMBwGCisGAQQBgjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3
# DQEJBDEiBCCmDP7qamKq7bao8/L1hzHEQvSEY/hGnroHQvkAREfdVjANBgkqhkiG
# 9w0BAQEFAASCAgBWzPaEVY1wDkASRCzXk5fCV6GErhQ+pOURGWLJ3ZXpilyHqFme
# eTsBNMI82sTMgLtEoNoknCD21yt0n0eMxFZxp2LlWy3nekczhae7S7XDoMMeqxVc
# CaxHeUpvn59DlNoyazOTf4/26ZwYCw9eqG83DQfPFKNDmXm68mnJS+Ubaf1ajw/+
# Cs58MUDiW9V66QPksjxviAYHQbyFPsnw5Xom5ydGT2Bag/7GH7A2a8LXz4Exsrwe
# 4ND+nUhYyVZMvn0j9bguQg7bXJl3ngPiNKOHIuWO764oVNL8+GtVSwIY6FGcqI05
# 2w3+svQ2QA1XB/aQwPfBcdCQdWpyyRr1vIJyIPGayTWITjO6VoJQLf0jXyqRtAsI
# X9AM3Yv6EiKQARwbgKXjlSzWSO+s59BMyh5jogF/5fPdjXjQModjvHBqCxbw4T85
# 2lmX5W2zyRzFK75iYU7zDrD5G20t/afTNgA+CJUYfWkAHl3UBhadeDhDj06N8Z7y
# gGjvGrGw9ifg1/L+YArYFPx4e2adFAEh04SD29IunRdh1cUprEB8YpGxJRquipSq
# N5Y/ZyUpLd2A+EXmL0f7GZrnb3RTRq2quBfT6uhJ/N+YK6rrzPhcEKWJvTEu1vHK
# T7P7vCpTz/0U7tuFO/7daSGI3TLxbZXQpSsObLIMh29Ft4V8+dTTlOHjSKGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAqA7xhLjfEF
# gtHEdqeVdGgwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjA0MjgxNjA0MDNaMC8GCSqGSIb3DQEJBDEi
# BCC4FrfuUcJv9bs9hxtaUgXKtxsQcpP3lZfahpvMp3DtizANBgkqhkiG9w0BAQEF
# AASCAgCRp8KbrgAS5PdW7wzvOUmWOXkXKMTXqoR4WkRwD6xMyzoBqrvYvL2MXQUy
# NRgQ7CHGJYK2i0WhwhUuWw4rzoez+/IN5sj/hVOqXwwr4OG9cWYdMMTqrP4ScIHU
# Ik+bF+eVexzXN+3Mmn1vGqyCYzDaakb3cf9xtj3N4lmzp0oMCIruowLZt1rT5yCT
# EdAtmYCTMXHa4NFzaULIyP1nrMv/Z+px8hupA2tC+8u5hhV4dsk3yK19c8axKzZO
# JOtKJFI48bbe0XzvshHKhmxvHDqhLprnNzGMLpKjzyKpm7Sr+K8M9fb2BoJvFSSg
# 9yfGU7niz4UNfrywxp/kNGkCgoc0OOnlcjk88k5qP8a6DqJVkkimSncIgA+ZMi9I
# fMLeddTSCVXa/TMpyhNI+JnCJP5qYUlAt7p6NcvPbw+0JOq9pe/QLtLwlUH052Go
# gVF24m/7HmUnk4aZJHEH0fB883+UDLrdrXt7V0xkrTHMyssr/Mh420+k0H+VMsUr
# T6MutlFQW40zEWET1IgDfou1bBtt0wxCLIN0jUzts9+cBywCZMc4rL52BIrv74Yi
# +1bkUwP7A2T+t8Y2sPmY6N/jWue2zQBKUGxeAzRH60HDNdmKc1jk+HPXbwe6C36O
# dcfe0J/idOJpcFO2fCpK3RsKJTyD+7elwavXxoJ766O4zUePiA==
# SIG # End signature block
