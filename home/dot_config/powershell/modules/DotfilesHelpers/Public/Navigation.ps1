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
    # Overlapping roots (one inside another, or the same folder twice) reach a
    # checkout more than once; it is listed, and later queried with git, once.
    $seen = New-CdwtPathSet
    foreach ($root in Get-CdwtRoot) {
        foreach ($dir in [System.IO.Directory]::GetDirectories($root)) {
            if (Test-CdwtCheckout $dir) {
                if ($seen.Add($dir)) {
                    [pscustomobject]@{ Name = [System.IO.Path]::GetFileName($dir); Branch = ''; Path = $dir }
                }
                continue
            }
            try { $subs = [System.IO.Directory]::GetDirectories($dir) } catch { continue }
            foreach ($sub in $subs) {
                if ((Test-CdwtCheckout $sub) -and $seen.Add($sub)) {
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
    # With a query (the user's Name), extended search is off so characters
    # such as ' ^ $ ! | are matched literally instead of as fzf operators,
    # which could otherwise filter out every candidate cdwt matched.
    $fzfArgs = @('-i', '--prompt=worktree> ', '--height=20', '--no-multi', '--delimiter=\t')
    if ($Query) { $fzfArgs += @('--no-extended', "--query=$Query") }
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
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCDFrNe6INDbRiXr
# g2SDnI76ZwvWTKxeP5f3RXA9IssmsqCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCA3AJxPzdZ3XodBiYtw90UfmJ4Dgef4Y7xcqqvdNm1XVTANBgkqhkiG
# 9w0BAQEFAASCAgBMvYJR4VyXPrR+yXYPvdaW9vX+8KXGlpzpLxOcqQcewyt0OdmR
# a+4oxnoBdtlHGycL3dx79yKOACqs6yvK2O9AxStLXtYJ1ScG9u2AhcHioUJ3vhXl
# LiFLIIjB/xsMDaing4WLYV0bjRXocmuYaSwMR574oApgbcN9NLKoFwc693IZj0AR
# q6+1T0qAz9qhLnImw7pQMcQ+lbjs4/FCt2HLMhuHHIHTPxr4SM1849Ev9DySmr2p
# Y1rMDTJd/J4ZTPX35pS+gdpsLUZP2vyEdGVeHo8AsYskgulLQUfodcm1bK8K1l2x
# O6i4ZiCU+2jYXxdGkhJNyDEVAtlRrHuqUZS9bYFtOE4n7JeJfGInGNCNVdb4jBzn
# nmPH/Dm6t5FbMFY2+f1zmLqc/Cg+eiOanPOysTJX3rm1/r2+czZQK/1RZOV4QtGo
# JFWsBOITP0eablPIPqiZ1kUXE5imfURwET3K3MFyWCAv26sjRWewO4/dshYs6jVW
# 2wXu9DKvOmsAYfEf9JtFUrlRAG3TziOKLuhw67dmmujDeDmuEnXJHmCzfFOyHSU7
# vT1GO1KdWzlOvLs55MRQ1M5+2crtk+krorC9UtwTtx31d43xc9FLOLcz6Ji9j+Hy
# slnbdRjcfL2FD2nRyxEb0QrBDW72DrPpZP6CzSgCTtBCceAhic7ny+JqpaGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAqA7xhLjfEF
# gtHEdqeVdGgwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjAyMTAxNjM4NDdaMC8GCSqGSIb3DQEJBDEi
# BCCg3VcYxtwvK/lce3TON44VGWwPJYpVg6aW0/CTr/oQBTANBgkqhkiG9w0BAQEF
# AASCAgDObIXq/1zzyAK+yfj/HRqNrQFM+6wzZWWL5J+c2WiUP+WZIUeozxOxyxkI
# B2LKjoOvnholayT8mn0dgJMaVL7GWrItZZzlehxs2dG5w9B9RHXPpUDQqfaEUwJO
# m6JwV4vJMtAnytXBfdVhi0dvTr7AWdDHlsJKcOqTBMUJYEw5zsIaemVwS1WUieSw
# 58ZPlssrdAthANJANBJ9kxrDFN2Y9bZOtmTTW6kEEVnFojiB7Jz3sez8bUmzW7UY
# ED3EBsHaqD2FLRqI9iZcydeg01+e92+bNejhMflYzhh+E6o0Et0OH5WmXK59DTm7
# MF0O11XUaF9YIf3cGQqq7p+0fr6bSkHCkVbrJO5eB1rNDqQFVEc10hFf6L58IvhK
# 0PSwwfWt71RzSS4R8nhyH9+hLW+wu2W7pl888+hg1KoQx8m4a2+nePuXOomETpO5
# oZUZ6WEUi+ZRwBGi6jEUHCItVHxTzY79Lc106AgHFXnJCr/3d9LuUBx/ajKf9UOm
# d4b0YevS4wODUY0nG1qml6CkoxoiQgwBZqLk9Kobr/5CVg2P4nQTAwKcMttmPRnr
# qHczSLoIeelKnrJaYO3sgGsk+mwhjoAWCKn3brHAzq4HkSS60FcTlm5V9RYc1dGa
# 7ZcXle/BJDOhkhn3lcT42uJHcWnfkJlDIR+Mpt/gf+IKfpaBkA==
# SIG # End signature block
