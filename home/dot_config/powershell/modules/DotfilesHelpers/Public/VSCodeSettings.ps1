# VS Code user settings utilities
#
# VS Code owns the user-level settings.json, and it is routinely hand-edited
# (comments, trailing commas, per-machine tweaks). Rather than managing the whole
# file in git, these helpers add only the missing keys they care about by
# splicing text into the existing document. Comments, ordering and every other
# setting are left byte-for-byte untouched.

function Get-JsonCommentMask {
    <#
    .SYNOPSIS
    Returns the text with // and /* */ comments blanked out, keeping its length.

    .DESCRIPTION
    Comment characters are replaced with spaces (line breaks are kept) and string
    literals are left alone, so an index found in the masked text is also a valid
    index in the original text. This allows splicing into a JSONC document
    without disturbing its comments.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Text
    )

    $chars = $Text.ToCharArray()
    $len = $chars.Length
    $inString = $false
    $escaped = $false
    $i = 0

    while ($i -lt $len) {
        $c = $chars[$i]
        $next = if ($i + 1 -lt $len) { $chars[$i + 1] } else { [char]0 }

        if ($inString) {
            if ($escaped) { $escaped = $false }
            elseif ($c -eq '\') { $escaped = $true }
            elseif ($c -eq '"') { $inString = $false }
            $i++
            continue
        }

        if ($c -eq '"') {
            $inString = $true
            $i++
            continue
        }

        if ($c -eq '/' -and $next -eq '/') {
            while ($i -lt $len -and $chars[$i] -ne "`n") {
                if ($chars[$i] -ne "`r") { $chars[$i] = ' ' }
                $i++
            }
            continue
        }

        if ($c -eq '/' -and $next -eq '*') {
            $chars[$i] = ' '
            $chars[$i + 1] = ' '
            $i += 2
            while ($i -lt $len -and -not ($chars[$i] -eq '*' -and $i + 1 -lt $len -and $chars[$i + 1] -eq '/')) {
                if ($chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                $i++
            }
            if ($i -lt $len) {
                $chars[$i] = ' '
                if ($i + 1 -lt $len) { $chars[$i + 1] = ' ' }
                $i += 2
            }
            continue
        }

        $i++
    }

    return -join $chars
}

function Get-VSCodeUserSettingsPath {
    <#
    .SYNOPSIS
    Returns the well-known VS Code user-level settings.json locations on Windows.

    .DESCRIPTION
    Covers VS Code stable and Insiders. Paths are returned whether or not they
    exist; callers are expected to skip missing files.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    if (-not $env:APPDATA) {
        return @()
    }

    return @(
        (Join-Path $env:APPDATA 'Code\User\settings.json'),
        (Join-Path $env:APPDATA 'Code - Insiders\User\settings.json')
    )
}

function Set-VSCodeLocalHistoryExclude {
    <#
    .SYNOPSIS
    Adds glob patterns to the VS Code user setting workbench.localHistory.exclude.

    .DESCRIPTION
    Keeps plaintext temp files (for example the editor file `sops edit` writes
    under %TEMP%) out of VS Code Local History, which would otherwise keep a
    plaintext copy under %APPDATA%\Code\User\History.

    The existing settings.json is parsed (JSONC allowed) to find which patterns
    are missing, then only those are spliced into the original text. Existing
    settings, comments and formatting are preserved, and patterns that are
    already present (with any value) are left as they are. A timestamped .bak
    copy is written before a changed file is saved. Files that do not exist are
    skipped; VS Code creates the file itself.

    .PARAMETER Pattern
    Glob patterns to exclude from Local History.

    .PARAMETER SettingsPath
    One or more settings.json paths. Defaults to the VS Code and VS Code
    Insiders user settings.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Pattern,

        [Parameter()]
        [string[]]$SettingsPath
    )

    if (-not $SettingsPath) {
        $SettingsPath = Get-VSCodeUserSettingsPath
    }

    $key = 'workbench.localHistory.exclude'
    $results = @()

    foreach ($path in $SettingsPath) {
        if (-not (Test-Path -LiteralPath $path)) {
            Write-Verbose "VS Code settings not found at: $path (skipping)"
            continue
        }

        try {
            $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($raw)) {
                $raw = '{}'
            }

            $parsed = (Remove-JsonComment -Text $raw) | ConvertFrom-Json -ErrorAction Stop
            if ($parsed -isnot [pscustomobject]) {
                throw 'settings.json does not contain a JSON object'
            }

            $existingProp = $parsed.PSObject.Properties[$key]
            $current = @()
            if ($existingProp) {
                if ($existingProp.Value -isnot [pscustomobject]) {
                    throw "'$key' is not a JSON object"
                }
                $current = @($existingProp.Value.PSObject.Properties.Name)
            }

            $missing = @($Pattern | Where-Object { $current -cnotcontains $_ })
            if ($missing.Count -eq 0) {
                Write-Verbose "Local History excludes already set at: $path"
                $results += [pscustomobject]@{ Path = $path; Changed = $false; Status = 'AlreadySet'; Added = @() }
                continue
            }

            $nl = if ($raw -match "`r`n") { "`r`n" } else { "`n" }
            $mask = Get-JsonCommentMask -Text $raw
            $entries = @(
                foreach ($p in $missing) {
                    $escaped = $p.Replace('\', '\\').Replace('"', '\"')
                    "        `"$escaped`": true"
                }
            ) -join ",$nl"

            if ($existingProp) {
                $match = [regex]::Match($mask, '"workbench\.localHistory\.exclude"\s*:\s*\{')
                if (-not $match.Success) {
                    throw "Could not locate '$key' in the file text"
                }
                $insertAt = $match.Index + $match.Length
                $insert = if ($current.Count -gt 0) { "$nl$entries," } else { "$nl$entries$nl    " }
            }
            else {
                $insertAt = $mask.IndexOf('{') + 1
                if ($insertAt -lt 1) {
                    throw 'Could not locate the top-level object in the file text'
                }
                $hasOtherSettings = @($parsed.PSObject.Properties).Count -gt 0
                $insert = "$nl    `"$key`": {$nl$entries$nl    }"
                $insert += if ($hasOtherSettings) { ',' } else { $nl }
            }

            $updated = $raw.Insert($insertAt, $insert)

            # Never write a file we cannot read back with every pattern present.
            $check = (Remove-JsonComment -Text $updated) | ConvertFrom-Json -ErrorAction Stop
            $checkNames = @($check.PSObject.Properties[$key].Value.PSObject.Properties.Name)
            foreach ($p in $Pattern) {
                if ($checkNames -cnotcontains $p) {
                    throw "Patched settings did not contain '$p'"
                }
            }

            if ($PSCmdlet.ShouldProcess($path, "Add $($missing.Count) pattern(s) to $key")) {
                $backup = "$path.$(Get-Date -Format 'yyyyMMddHHmmss').bak"
                Copy-Item -LiteralPath $path -Destination $backup -ErrorAction Stop
                [System.IO.File]::WriteAllText($path, $updated, (New-Object System.Text.UTF8Encoding($false)))
                Write-Host "[OK] Added $($missing.Count) pattern(s) to $key at: $path" -ForegroundColor Green
                $results += [pscustomobject]@{ Path = $path; Changed = $true; Status = 'Updated'; Added = $missing }
            }
            else {
                $results += [pscustomobject]@{ Path = $path; Changed = $false; Status = 'WhatIf'; Added = $missing }
            }
        }
        catch {
            Write-Warning "Could not update VS Code settings at '$path': $_"
            $results += [pscustomobject]@{ Path = $path; Changed = $false; Status = 'Error'; Added = @() }
        }
    }

    return $results
}
