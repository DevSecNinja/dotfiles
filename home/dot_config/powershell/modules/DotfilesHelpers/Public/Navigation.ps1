# Navigation helpers

function Set-LocationUp { Set-Location .. }
function Set-LocationUpUp { Set-Location ..\.. }

# --- cdwt: jump to a git worktree by branch or folder name -------------------
# Entries are objects with Name (folder), Branch ('' when detached) and Path.

function Test-CdwtWindows {
    [System.IO.Path]::DirectorySeparatorChar -eq '\'
}

function New-CdwtPathSet {
    # Paths compare case-insensitively on Windows only.
    $comparer = if (Test-CdwtWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    New-Object 'System.Collections.Generic.HashSet[string]' $comparer
}

function Get-CdwtRoot {
    # $env:CDWT_ROOTS (PathSeparator-delimited) or <projects> and
    # <projects>\copilot-worktrees. Missing roots are skipped; relative roots
    # resolve against the current PowerShell location.
    $roots = if (-not [string]::IsNullOrWhiteSpace($env:CDWT_ROOTS)) {
        $env:CDWT_ROOTS -split [regex]::Escape([string][System.IO.Path]::PathSeparator)
    }
    else {
        $projects = Get-ProjectsPath
        @($projects, (Join-Path $projects 'copilot-worktrees'))
    }

    foreach ($root in $roots) {
        $root = "$root".Trim().Trim('"')
        if (-not $root) { continue }
        try {
            $root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($root)
        }
        catch { continue }
        if ([System.IO.Directory]::Exists($root)) {
            $trimmed = $root.TrimEnd('\', '/')
            if ($trimmed -and -not $trimmed.EndsWith(':')) { $trimmed } else { $root }
        }
    }
}

function Test-CdwtCheckout([string]$Path) {
    $git = [System.IO.Path]::Combine($Path, '.git')
    [System.IO.Directory]::Exists($git) -or [System.IO.File]::Exists($git)
}

function Get-CdwtFolderEntry {
    # Checkouts one or two levels below each root (folders with a .git entry).
    # Never descends into a checkout, so it stays a cheap directory listing.
    foreach ($root in Get-CdwtRoot) {
        foreach ($dir in [System.IO.Directory]::GetDirectories($root)) {
            if (Test-CdwtCheckout $dir) {
                [pscustomobject]@{ Name = [System.IO.Path]::GetFileName($dir); Branch = ''; Path = $dir }
                continue
            }
            try { $subs = [System.IO.Directory]::GetDirectories($dir) } catch { continue }
            foreach ($sub in $subs) {
                if (Test-CdwtCheckout $sub) {
                    [pscustomobject]@{ Name = [System.IO.Path]::GetFileName($sub); Branch = ''; Path = $sub }
                }
            }
        }
    }
}

function ConvertTo-CdwtLocalPath([string]$Path) {
    # git records worktree paths as created: D:/x from Windows, /mnt/d/x from WSL.
    if (Test-CdwtWindows) {
        if ($Path -match '^/mnt/([a-zA-Z])(/.*)?$') {
            $Path = '{0}:{1}' -f $Matches[1].ToUpperInvariant(), $(if ($Matches[2]) { $Matches[2] } else { '/' })
        }
        return $Path.Replace('/', '\')
    }
    if ($Path -match '^([A-Za-z]):[\\/](.*)$' -and [System.IO.Directory]::Exists('/mnt')) {
        return '/mnt/{0}/{1}' -f $Matches[1].ToLowerInvariant(), $Matches[2].Replace('\', '/')
    }
    $Path
}

function ConvertFrom-CdwtPorcelain([string]$Text) {
    $path = $null
    $branch = ''
    $bare = $false
    foreach ($line in (($Text -replace "`r", '') -split "`n") + '') {
        if ($line -like 'worktree *') {
            $path = ConvertTo-CdwtLocalPath $line.Substring(9)
        }
        elseif ($line -like 'branch *') {
            $branch = $line.Substring(7) -replace '^refs/heads/', ''
        }
        elseif ($line -eq 'bare') {
            $bare = $true
        }
        elseif ($line -eq '') {
            if ($path -and -not $bare -and [System.IO.Directory]::Exists($path)) {
                $name = [System.IO.Path]::GetFileName($path.TrimEnd('\', '/'))
                [pscustomobject]@{ Name = $name; Branch = $branch; Path = $path }
            }
            $path = $null
            $branch = ''
            $bare = $false
        }
    }
}

function Get-CdwtGitEntry([string[]]$Repository) {
    # Runs `git worktree list --porcelain` for every repository at once:
    # starting the processes first and collecting afterwards keeps the total
    # close to the slowest single call instead of the sum of all of them.
    if (-not $Repository) { return }
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { return }

    $jobs = foreach ($repo in $Repository) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $git.Source
        $psi.Arguments = '-C "{0}" worktree list --porcelain' -f $repo
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        # An inherited GIT_DIR (or similar) would override -C.
        foreach ($name in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE') {
            $psi.EnvironmentVariables.Remove($name)
        }
        try {
            $proc = [System.Diagnostics.Process]::Start($psi)
        }
        catch {
            Write-Verbose "cdwt: failed to run git in '$repo': $($_.Exception.Message)"
            continue
        }
        [pscustomobject]@{
            Process = $proc
            Output  = $proc.StandardOutput.ReadToEndAsync()
            Error   = $proc.StandardError.ReadToEndAsync()
        }
    }

    foreach ($job in $jobs) {
        $text = $job.Output.GetAwaiter().GetResult()
        $null = $job.Error.GetAwaiter().GetResult()
        $job.Process.WaitForExit()
        $job.Process.Dispose()
        ConvertFrom-CdwtPorcelain $text
    }
}

function Get-CdwtGitTarget([object[]]$FolderEntry) {
    # One checkout per git repository to run `git worktree list` in: every
    # repository with linked worktrees, plus a linked worktree for each
    # repository outside the roots (found via the
    # "gitdir: <repo>/.git/worktrees/<name>" line of its .git file).
    $main = New-CdwtPathSet
    $linked = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $FolderEntry) {
        $gitPath = [System.IO.Path]::Combine($entry.Path, '.git')
        if ([System.IO.Directory]::Exists([System.IO.Path]::Combine($gitPath, 'worktrees'))) {
            [void]$main.Add((ConvertTo-CdwtLocalPath $gitPath).TrimEnd('\', '/'))
            $entry.Path
        }
        elseif ([System.IO.File]::Exists($gitPath)) {
            $linked.Add($entry.Path)
        }
    }

    foreach ($dir in $linked) {
        try {
            $line = [System.IO.File]::ReadAllLines([System.IO.Path]::Combine($dir, '.git'))[0]
        }
        catch { continue }
        if ($line -notmatch '^gitdir: (.+?)[\\/]worktrees[\\/][^\\/]+[\\/]?$') { continue }
        if ($main.Add((ConvertTo-CdwtLocalPath $Matches[1]).TrimEnd('\', '/'))) {
            $dir
        }
    }
}

function Merge-CdwtEntry([object[]]$FolderEntry) {
    $repos = @(Get-CdwtGitTarget $FolderEntry)

    # git entries first so they win over the branch-less folder entries.
    $seen = New-CdwtPathSet
    $merged = foreach ($entry in @(Get-CdwtGitEntry $repos) + @($FolderEntry)) {
        if (-not $entry) { continue }
        if ($seen.Add($entry.Path.TrimEnd('\', '/'))) { $entry }
    }
    $merged | Sort-Object Name, Path
}

function Select-CdwtMatch([object[]]$Entry, [string]$Query, [string]$Level) {
    foreach ($e in $Entry) {
        $hit = switch ($Level) {
            'Exact' { $e.Name -eq $Query -or ($e.Branch -and $e.Branch -eq $Query) }
            'Prefix' { $e.Name.StartsWith($Query, [System.StringComparison]::OrdinalIgnoreCase) -or ($e.Branch -and $e.Branch.StartsWith($Query, [System.StringComparison]::OrdinalIgnoreCase)) }
            default { $e.Name.IndexOf($Query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or ($e.Branch -and $e.Branch.IndexOf($Query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) }
        }
        if ($hit) { $e }
    }
}

function Test-CdwtCanPick {
    $env:CDWT_FZF -ne '0' -and
    -not [Console]::IsInputRedirected -and
    -not [Console]::IsOutputRedirected -and
    [bool](Get-Command fzf -CommandType Application -ErrorAction SilentlyContinue)
}

function Select-CdwtWithFzf([object[]]$Entry, [string]$Query) {
    $fzfArgs = @('-i', '--prompt=worktree> ', '--height=20', '--no-multi', '--delimiter=\t')
    if ($Query) { $fzfArgs += "--query=$Query" }
    $line = $Entry | ForEach-Object { "{0}`t{1}`t{2}" -f $_.Name, $(if ($_.Branch) { $_.Branch } else { '-' }), $_.Path } |
        fzf @fzfArgs
    if ($line) { ($line -split "`t")[2] }
}

function Format-CdwtEntry([object[]]$Entry) {
    ($Entry | ForEach-Object {
            '{0,-36} {1,-44} {2}' -f $_.Name, $(if ($_.Branch) { $_.Branch } else { '-' }), $_.Path
        }) -join [Environment]::NewLine
}

function Get-CdwtCompletion([string]$WordToComplete) {
    # Folder and branch names, cached for 30 seconds so repeated Tab presses
    # don't rerun git.
    $now = [DateTime]::UtcNow
    if (-not $script:CdwtNameCache -or ($now - $script:CdwtNameCacheTime).TotalSeconds -ge 30) {
        $entries = Merge-CdwtEntry @(Get-CdwtFolderEntry)
        $script:CdwtNameCache = @($entries | ForEach-Object { $_.Name; if ($_.Branch) { $_.Branch } }) | Sort-Object -Unique
        $script:CdwtNameCacheTime = $now
    }
    # The word arrives with any opening quote the user typed.
    $word = $WordToComplete -replace '^[''"]', '' -replace '[''"]$', ''
    $pattern = [System.Management.Automation.WildcardPattern]::Escape($word) + '*'
    foreach ($name in $script:CdwtNameCache) {
        if ($name -notlike $pattern) { continue }
        # The completion text is inserted as source: quote anything that is
        # not a plain word.
        $text = if ($name -match '^[\w./\\:+-]+$') { $name } else { "'" + ($name -replace "'", "''") + "'" }
        [System.Management.Automation.CompletionResult]::new($text, $name, 'ParameterValue', $name)
    }
}

function Get-ProjectWorktree {
    <#
    .SYNOPSIS
        Lists the git checkouts (repositories and worktrees) that cdwt knows.
    .DESCRIPTION
        Scans the cdwt roots one or two levels deep for folders with a .git
        entry and adds the branch of every linked worktree from
        `git worktree list --porcelain`. Roots come from $env:CDWT_ROOTS
        (separated by [IO.Path]::PathSeparator) or default to Get-ProjectsPath
        and its copilot-worktrees subfolder; missing roots are skipped.
    .PARAMETER Name
        Optional filter: only entries whose folder or branch contains it.
    .EXAMPLE
        Get-ProjectWorktree openclaw
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string]$Name
    )

    $entries = Merge-CdwtEntry @(Get-CdwtFolderEntry)
    if ($Name) {
        Select-CdwtMatch $entries $Name 'Substring'
    }
    else {
        $entries
    }
}

function Set-LocationWorktree {
    <#
    .SYNOPSIS
        cd into a git worktree or repository by branch or folder name (cdwt).
    .DESCRIPTION
        Resolves Name against both the folder name and the checked-out branch,
        so a worktree whose folder differs from its branch can be reached by
        either. Matching is case-insensitive: an exact folder or branch match
        wins, then a unique prefix, then a unique substring.

        A plain folder scan runs first and an exact folder-name match changes
        directory without running git. Otherwise `git worktree list
        --porcelain` runs in parallel, only for repositories that have linked
        worktrees.

        When several checkouts match they are listed in the error, or picked
        with fzf when it is installed and the console is interactive. Set
        $env:CDWT_FZF = '0' to never open fzf. Without Name, fzf opens a picker
        over every checkout.
    .PARAMETER Name
        Branch name, worktree folder name, or a unique prefix/substring of
        either. Tab-completes from the known folder and branch names.
    .PARAMETER List
        List the known checkouts instead of changing directory.
    .EXAMPLE
        cdwt devsecninja-openclaw-trek-read-only
        Jumps to the worktree that has that branch checked out, whatever its
        folder is called.
    .EXAMPLE
        cdwt -List
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [ArgumentCompleter({
                param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
                $module = Get-Module DotfilesHelpers
                if (-not $module) { return }
                & $module { param($w) Get-CdwtCompletion $w } $wordToComplete
            })]
        [string]$Name,

        [Alias('l')]
        [switch]$List
    )

    $folders = @(Get-CdwtFolderEntry)

    # Fast path: an exact folder-name match needs no git at all.
    if ($Name -and -not $List) {
        $exact = @(Select-CdwtMatch $folders $Name 'Exact')
        if ($exact.Count -eq 1) {
            Set-Location -LiteralPath $exact[0].Path
            return
        }
    }

    $entries = @(Merge-CdwtEntry $folders)
    if ($entries.Count -eq 0) {
        Write-Error "cdwt: no git checkouts found under: $((Get-CdwtRoot) -join ', ')"
        return
    }

    if ($List) {
        if ($Name) { return Select-CdwtMatch $entries $Name 'Substring' }
        return $entries
    }

    $canPick = Test-CdwtCanPick
    if (-not $Name) {
        if (-not $canPick) {
            Write-Error 'Usage: cdwt <name>  (install fzf for an interactive picker; see cdwt -List)'
            return
        }
        $path = Select-CdwtWithFzf $entries ''
        if ($path) { Set-Location -LiteralPath $path }
        return
    }

    foreach ($level in 'Exact', 'Prefix', 'Substring') {
        $hits = @(Select-CdwtMatch $entries $Name $level)
        if ($hits.Count -eq 0) { continue }
        if ($hits.Count -eq 1) {
            Set-Location -LiteralPath $hits[0].Path
            return
        }
        if ($canPick) {
            $path = Select-CdwtWithFzf $hits $Name
            if ($path) { Set-Location -LiteralPath $path }
            return
        }
        Write-Error ("cdwt: '{0}' matches {1} checkouts; be more specific:{2}{3}" -f $Name, $hits.Count, [Environment]::NewLine, (Format-CdwtEntry $hits))
        return
    }

    Write-Error "cdwt: no worktree or repository matches '$Name'"
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCz6R71/CidVbmu
# wM8YD4hzJ7pelcgzPW7S0RT7SOU9raCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCDO9R1Zyx04BqwT7yIZ8JeOur+b0JkXfyef0B5mvCNHSDANBgkqhkiG
# 9w0BAQEFAASCAgCuMhKZ/SD6bO8aCyXp0fMSi3dfq4iBsFrbH16t1QkRTJBQpZq5
# ONSw2/4Z3nXd0Em2napYAjm9jGlTwp9uZxyST84RQW+yzZwQh87kYBqkctkA/jDd
# orG0QrEAG2tUJv7lYg2eQLdTOywv0Qs4QtKZSdFIGO/ZtKr4PHLqx0YkmZe6FAD5
# WcRT+axSpPtw+kAaMGuut3KIA7nM+8qBfTrPo5RRzN0/AUY7fq5DCZGV1pxrwv67
# nc7YXxVjCxbjGPPqcs5Oinc3mKxgGn0UtmOO/16d8HBYeh8mymXtX+tOPq1rnzws
# hBYF3N6Wvz2EfXKTB6je/2EjBOqJZg0B0KsENUa6CFYQt551/6evpYihhAdBDqW+
# crTaBBbDJ2yuGUHSXzzF6nFKdL++FjCyJV0wtzSsal6yzU+7Ke78VsebrJyg2jPr
# CISVX/KcQMn898jVSDmTGigZ2XaZP0EwRd78t7PZbEzndErzqWPrMJIdZEC0YfUI
# I8OsawvffQP6q1Y3xAWMfAxI1gNMzZHdw2Vywu9gnnKo5QQLdlKKfYm/AZOrDkYK
# Xc0XZxFtMvwWuBC16ePLLqfs50so/pmaVcbE8sHLyzYwJRAr2VFpDBjluVo6JPkO
# FIvIM6xWSgTZgwBJQhQjEHa80TRY/PYOYlI6PSZN8LhAkkam16ZG0UkKxKGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMjgxMTU4MTFaMC8GCSqGSIb3DQEJBDEi
# BCCKLr/79XT9BtlnjBJv5H9BwSZRTUlOW/JUMK35moGRlzANBgkqhkiG9w0BAQEF
# AASCAgBdTwtpf3K4fheZEMePzflW9OFaoEG6ajIy63FoZIXVzVXAzedxt1Wo+2fn
# Iq8Pz1RUFtI5Gpq2x/H/q82tsGlBuEfglCOlqJYtqg1IEdi5FgEbv4NDhC+F+aO7
# K5d+8MufatdRlj/drML29rSjY3e236w5vuDdd3T1ZLoD/zf4vlJTlfNXzmeqlGf4
# mw43ge6CVNrTSysErbzRnCU8zjNzVySJP7ufFGaeBOlrM83T0L9FiJXA4a/Cp8dF
# VGzeYoz3wjT1o3RCZteA6z8YZv1yXlHC/T3KhqZLoD+KuQ9TOijL5QFpqJuy5nhp
# iVO6OrwFwFU0LgLYuppLL1+52DL/2SZ3TskuD7oaYWS0TpXPS5qyo9OkAfqKrbsV
# Iuk2CEsqU8w2ndHlEL+3ebBBXf15p5wDCKBOq3bnMtdFQdJrk9RhSdF4vYagEgz/
# 5XBJ5YNUW5tXS23HOn9WVrS1uXVB6nayL9lWDvvlTvYM0yXBNkQYC4QGurUvGWm2
# ZbT7i5qlhiXqWTkshw2gUBc/2nT2Ro4pCR2dTn+EI4DAFEH4WSCKii6ayzPf/iqB
# zXMuCXWeXwR4mpy8K87R9f370mOptJxjrHShm9ZWRy5Oa4KykUCUAd8q4j+KwQ1h
# ZW4no7hcZT7fmslBrVEe6tclFKiFaeR2BT15C8GRf0n2xpg0+g==
# SIG # End signature block
