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

function Find-JsonTopLevelObjectStart {
    <#
    .SYNOPSIS
    Returns the index just after the opening brace of a top-level object property.

    .DESCRIPTION
    Works on comment-masked text (see Get-JsonCommentMask). Only a property at
    nesting depth 1 matches, so a same-named key inside a nested object is
    ignored. Returns -1 when the property is absent or is not an object.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string]$Mask,

        [Parameter(Mandatory)]
        [string]$Name
    )

    $depth = 0
    $len = $Mask.Length
    $i = 0
    while ($i -lt $len) {
        $c = $Mask[$i]
        if ($c -eq '"') {
            $start = $i + 1
            $i++
            while ($i -lt $len -and $Mask[$i] -ne '"') {
                if ($Mask[$i] -eq '\') { $i++ }
                $i++
            }
            $text = if ($i -le $len) { $Mask.Substring($start, [Math]::Min($i, $len) - $start) } else { '' }
            $i++
            if ($depth -eq 1 -and $text -ceq $Name) {
                $rest = $Mask.Substring([Math]::Min($i, $len))
                $m = [regex]::Match($rest, '^\s*:\s*\{')
                if ($m.Success) {
                    return $i + $m.Length
                }
            }
            continue
        }

        if ($c -eq '{' -or $c -eq '[') { $depth++ }
        elseif ($c -eq '}' -or $c -eq ']') { $depth-- }
        $i++
    }

    return -1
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

function Test-VSCodeLocalHistoryExcluded {
    <#
    .SYNOPSIS
    Returns $true when a settings.json enables a Local History exclude pattern.

    .DESCRIPTION
    Reads the active (non-comment) workbench.localHistory.exclude object and
    requires the pattern to be present with the value true. A missing file, a
    parse error, a commented-out entry or an entry set to false all return $false.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$SettingsPath,

        [Parameter(Mandatory)]
        [string]$Pattern
    )

    if (-not (Test-Path -LiteralPath $SettingsPath -PathType Leaf)) {
        return $false
    }

    try {
        $raw = [System.IO.File]::ReadAllText($SettingsPath, (New-Object System.Text.UTF8Encoding($false)))
        $parsed = (Remove-JsonComment -Text $raw) | ConvertFrom-Json -ErrorAction Stop
        $prop = $parsed.PSObject.Properties['workbench.localHistory.exclude']
        if (-not $prop -or $prop.Value -isnot [pscustomobject]) {
            return $false
        }
        $entry = $prop.Value.PSObject.Properties | Where-Object { $_.Name -ceq $Pattern } | Select-Object -First 1
        return ($null -ne $entry -and $entry.Value -is [bool] -and $entry.Value -eq $true)
    }
    catch {
        return $false
    }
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
    skipped, unless -CreateIfMissing is given and the VS Code user directory
    already exists.

    .PARAMETER Pattern
    Glob patterns to exclude from Local History.

    .PARAMETER CreateIfMissing
    Create settings.json when it is absent but its parent directory exists.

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
        [string[]]$SettingsPath,

        [Parameter()]
        [switch]$CreateIfMissing
    )

    if (-not $SettingsPath) {
        $SettingsPath = Get-VSCodeUserSettingsPath
    }

    $key = 'workbench.localHistory.exclude'
    $results = @()

    foreach ($path in $SettingsPath) {
        $exists = Test-Path -LiteralPath $path
        $createNew = $false
        if (-not $exists) {
            # Only create settings.json when the VS Code user directory exists,
            # so an uninstalled editor is not given a stray profile folder.
            if ($CreateIfMissing -and (Test-Path -LiteralPath (Split-Path -Parent $path) -PathType Container)) {
                $createNew = $true
            }
            else {
                Write-Verbose "VS Code settings not found at: $path (skipping)"
                continue
            }
        }

        try {
            # UTF-8 explicitly: Windows PowerShell 5.1 would read a BOM-less file as ANSI.
            $raw = if ($createNew) { '' } else { [System.IO.File]::ReadAllText($path, (New-Object System.Text.UTF8Encoding($false))) }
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
                $insertAt = Find-JsonTopLevelObjectStart -Mask $mask -Name $key
                if ($insertAt -lt 0) {
                    throw "Could not locate '$key' in the file text"
                }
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
                if (-not $createNew) {
                    $backup = "$path.$(Get-Date -Format 'yyyyMMddHHmmss').bak"
                    Copy-Item -LiteralPath $path -Destination $backup -ErrorAction Stop
                }
                $utf8 = New-Object System.Text.UTF8Encoding($false)
                if ($createNew) {
                    # CreateNew fails if another process created the file since the
                    # existence check, so a file we never read is never overwritten.
                    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
                    try {
                        $bytes = $utf8.GetBytes($updated)
                        $stream.Write($bytes, 0, $bytes.Length)
                    }
                    finally {
                        $stream.Dispose()
                    }
                }
                else {
                    [System.IO.File]::WriteAllText($path, $updated, $utf8)
                }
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
