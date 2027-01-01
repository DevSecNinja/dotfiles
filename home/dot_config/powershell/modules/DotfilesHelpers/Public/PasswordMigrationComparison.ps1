# Post-migration comparison: 1Password -> Bitwarden
#
# After an import (for example 1Password for iOS Credential Exchange into a
# self-hosted Bitwarden), reads both sides in memory with the `op` and `bw`
# CLIs, pairs items heuristically and lists what did not arrive or differs.
#
# Safety: read-only. Only `op --version`, `op item list`, `op item get -`,
# `bw status`, `bw sync`, `bw list items` and
# `bw list folders` run. Values are normalized and compared as SHA-256
# digests; no value, digest or CLI stdout is printed, logged or written to
# disk. Nothing in either vault is changed.
#
# This is independent of Test-PasswordMigration (the pre-migration checker):
# that one predicts problems, this one proves what arrived.
#
# See docs/password-migration-comparison.md for the user guide.

$script:PasswordComparisonBitwardenTypes = @{
    1 = 'Login'
    2 = 'SecureNote'
    3 = 'Card'
    4 = 'Identity'
    5 = 'SshKey'
    6 = 'BankAccount'
    7 = 'DriversLicense'
    8 = 'Passport'
}

# 1Password category -> the Bitwarden type(s) that keep it natively.
# Categories not listed have no Bitwarden equivalent.
$script:PasswordComparisonExpectedTypes = @{
    LOGIN                  = @('Login')
    PASSWORD               = @('Login')
    SECURE_NOTE            = @('SecureNote')
    CREDIT_CARD            = @('Card')
    IDENTITY               = @('Identity')
    SSH_KEY                = @('SshKey')
    BANK_ACCOUNT           = @('BankAccount')
    DRIVER_LICENSE         = @('DriversLicense', 'Identity')
    PASSPORT               = @('Passport', 'Identity')
    SOCIAL_SECURITY_NUMBER = @('Identity')
}

# 1Password field types whose values a target may reformat (case, spaces,
# dashes); every other field is compared exactly, apart from surrounding
# whitespace.
$script:PasswordComparisonLooseTypes = @('CREDIT_CARD_NUMBER', 'CREDIT_CARD_TYPE', 'PHONE', 'MONTH_YEAR', 'DATE', 'MENU')

# Fields 1Password derives from another field; Bitwarden derives them too.
$script:PasswordComparisonDerivedFields = @{
    SSH_KEY = @('public_key', 'fingerprint', 'key_type')
}

# Default severity per finding type, in report order.
#   Error    The item or a credential did not arrive intact.
#   Warning  The item arrived, but data on it is missing or different.
#   Info     Expected loss or a mapping worth knowing about.
$script:PasswordComparisonSeverity = [ordered]@{
    MissingItem            = 'Error'
    PasswordDiffers        = 'Error'
    UsernameDiffers        = 'Error'
    TotpMissing            = 'Error'
    TotpDiffers            = 'Error'
    PasskeyMissing         = 'Error'
    AmbiguousMatch         = 'Warning'
    UrlsMissing            = 'Warning'
    FieldMissing           = 'Warning'
    FieldValueDiffers      = 'Warning'
    NotesDiffer            = 'Warning'
    AttachmentsMissing     = 'Warning'
    TypeMapped             = 'Warning'
    ArchiveStateDiffers    = 'Warning'
    SectionsFlattened      = 'Info'
    TagsLost               = 'Info'
    FolderMapping          = 'Info'
    UnmatchedBitwardenItem = 'Info'
}

function Invoke-PasswordComparisonNative {
    <#
    .SYNOPSIS
        Run a native executable with separate stdout and stderr, in memory.
    .DESCRIPTION
        Uses System.Diagnostics.Process so stdout (item JSON) and stderr (the
        CLI's error text) stay apart without a temp file, UTF-8 is used in both
        directions on Windows PowerShell 5.1 as well, and a hung approval
        prompt is killed after -TimeoutSeconds instead of blocking forever.
        The child inherits the environment, so BW_SESSION reaches bw without
        appearing on a command line.
    .PARAMETER FilePath
        Executable to run.
    .PARAMETER ArgumentList
        Arguments, passed verbatim.
    .PARAMETER InputText
        Text written to stdin as UTF-8. stdin is closed either way.
    .PARAMETER TimeoutSeconds
        Kill the process and report TimedOut after this many seconds.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InputText,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 86400)]
        [int]$TimeoutSeconds = 600
    )

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.UseShellExecute = $false
    # Share the caller's console so the 1Password app integration sees the
    # same terminal session as a normal `& op` call.
    $psi.CreateNoWindow = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8

    if ($null -ne $psi.PSObject.Properties['ArgumentList']) {
        foreach ($argument in $ArgumentList) { $psi.ArgumentList.Add($argument) }
    }
    else {
        # .NET Framework has no ArgumentList: quote per the MSVCRT rules.
        $psi.Arguments = (@($ArgumentList | ForEach-Object {
                    if ($_ -notmatch '[\s"]' -and $_ -ne '') { $_ }
                    else { '"' + (($_ -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
                }) -join ' ')
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $deadlineMs = [long]$TimeoutSeconds * 1000
    $remainingMs = { [int][math]::Max(0, $deadlineMs - $clock.ElapsedMilliseconds) }
    $timedOut = {
        try { $process.Kill() } catch { Write-Verbose "Could not kill $FilePath after the timeout: $_" }
        [void]$process.WaitForExit(5000)
        [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = ''; TimedOut = $true }
    }
    try {
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        if (-not [string]::IsNullOrEmpty($InputText)) {
            $bytes = $utf8.GetBytes($InputText)
            $stdin = $process.StandardInput.BaseStream
            try {
                if (-not $stdin.WriteAsync($bytes, 0, $bytes.Length).Wait((& $remainingMs))) { return (& $timedOut) }
                if (-not $stdin.FlushAsync().Wait((& $remainingMs))) { return (& $timedOut) }
            }
            catch {
                # The child exited without reading all input; its exit code
                # and stderr below say why.
                Write-Verbose "Writing stdin to $FilePath stopped early: $($_.Exception.GetBaseException().Message)"
            }
        }
        try { $process.StandardInput.Close() } catch { Write-Verbose "Closing stdin of $FilePath failed: $_" }

        if (-not $process.WaitForExit((& $remainingMs))) { return (& $timedOut) }
        # The parameterless overload waits for the redirected streams to drain.
        $process.WaitForExit()

        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut   = $stdoutTask.GetAwaiter().GetResult()
            StdErr   = $stderrTask.GetAwaiter().GetResult()
            TimedOut = $false
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-PasswordComparisonCliPath {
    <#
    .SYNOPSIS
        Return the path of the op or bw CLI, or throw with install guidance.
    .PARAMETER Tool
        op or bw.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('op', 'bw')]
        [string]$Tool
    )

    $command = Get-Command -Name $Tool -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) {
        if ($Tool -eq 'op') {
            throw 'The 1Password CLI (op) was not found on PATH. Install it from https://developer.1password.com/docs/cli/get-started/ and enable Settings > Developer > Integrate with 1Password CLI.'
        }
        throw 'The Bitwarden CLI (bw) was not found on PATH. Install it with ''winget install Bitwarden.CLI'' (or see https://bitwarden.com/help/cli/).'
    }
    return $command.Source
}

function Invoke-PasswordComparisonCli {
    <#
    .SYNOPSIS
        Run one op or bw command and return its stdout, or throw a clear error.
    .DESCRIPTION
        Checks the exit code of every call (the process exit code, the
        equivalent of $LASTEXITCODE). The error names the operation, quotes
        the CLI's stderr and adds a hint for common failures: 1Password
        approval timed out or dismissed, not signed in, Bitwarden vault locked
        or BW_SESSION expired, server unreachable. stdout is never quoted
        because it can hold item JSON.
    .PARAMETER Tool
        op or bw; selects the hints.
    .PARAMETER Path
        Path of the executable.
    .PARAMETER Arguments
        Arguments for the CLI.
    .PARAMETER InputText
        Text piped to stdin.
    .PARAMETER Operation
        Human-readable description used in the error message.
    .PARAMETER TimeoutSeconds
        How long to wait, including an approval prompt.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('op', 'bw')]
        [string]$Tool,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InputText,

        [Parameter(Mandatory = $true)]
        [string]$Operation,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSeconds = 600
    )

    $result = Invoke-PasswordComparisonNative -FilePath $Path -ArgumentList $Arguments -InputText $InputText -TimeoutSeconds $TimeoutSeconds

    if ($null -eq $result -or $null -eq $result.PSObject.Properties['ExitCode']) {
        throw "$Operation returned no result from $Tool."
    }
    if ($result.TimedOut) {
        if ($Tool -eq 'op') {
            throw "$Operation did not finish within $TimeoutSeconds seconds. If 1Password asked for approval, approve it and run again; for a very large account raise -TimeoutSeconds."
        }
        throw "$Operation did not finish within $TimeoutSeconds seconds. Check that the Bitwarden server is reachable, or raise -TimeoutSeconds."
    }

    if ($result.ExitCode -ne 0) {
        $stderr = ([string]$result.StdErr).Trim()
        if ($stderr.Length -gt 500) { $stderr = $stderr.Substring(0, 500) + '...' }
        $hint = if ($Tool -eq 'op') {
            switch -Regex ($stderr) {
                '(?i)authori[sz]ation.*(timeout|timed out)|(?i)timed out waiting' { ' 1Password approval timed out: unlock 1Password, approve the prompt, then run again.'; break }
                '(?i)(dismissed|denied|declined|cancel)' { ' The 1Password approval prompt was dismissed; run again and approve it.'; break }
                '(?i)(not (currently )?signed in|no accounts? (configured|found)|sign ?in)' { ' Unlock the 1Password app with Settings > Developer > Integrate with 1Password CLI enabled, or run ''op signin''.'; break }
                default { '' }
            }
        }
        else {
            switch -Regex ($stderr) {
                '(?i)(vault is locked|invalid session|session.*(expired|invalid))' { ' BW_SESSION is expired or wrong: run ''$env:BW_SESSION = bw unlock --raw'' and try again.'; break }
                '(?i)not logged in' { ' Run ''bw config server <url>'' and ''bw login'' first, then ''$env:BW_SESSION = bw unlock --raw''.'; break }
                '(?i)(ECONNREFUSED|ENOTFOUND|ETIMEDOUT|getaddrinfo|fetch failed|self.signed|certificate)' { ' The Bitwarden server could not be reached; check ''bw config server'' and your network.'; break }
                default { '' }
            }
        }
        if ([string]::IsNullOrEmpty($stderr)) { $stderr = '(no error output)' }
        throw "$Operation failed ($Tool exit code $($result.ExitCode)): $stderr$hint"
    }

    return [string]$result.StdOut
}

function Split-PasswordComparisonJsonStream {
    <#
    .SYNOPSIS
        Split CLI output into individual JSON documents.
    .DESCRIPTION
        `op item get -` prints one JSON object per item back to back, which
        ConvertFrom-Json cannot parse in one go. This scans for top-level
        objects, skipping braces inside strings. A JSON array (bw, and
        `op item list`) is returned as-is.
    .PARAMETER Text
        Raw stdout.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [string])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text
    )

    $trimmed = $Text.Trim()
    if ($trimmed.Length -eq 0) { return }
    if ($trimmed[0] -eq '[') { return $trimmed }

    $documents = New-Object System.Collections.Generic.List[string]
    $depth = 0
    $inString = $false
    $escaped = $false
    $start = -1
    for ($i = 0; $i -lt $trimmed.Length; $i++) {
        $c = $trimmed[$i]
        if ($inString) {
            if ($escaped) { $escaped = $false }
            elseif ($c -eq '\') { $escaped = $true }
            elseif ($c -eq '"') { $inString = $false }
            continue
        }
        switch ($c) {
            '"' { $inString = $true }
            '{' {
                if ($depth -eq 0) { $start = $i }
                $depth++
            }
            '}' {
                $depth--
                if ($depth -lt 0) { throw 'The CLI returned malformed JSON (unbalanced braces).' }
                if ($depth -eq 0) { $documents.Add($trimmed.Substring($start, $i - $start + 1)) }
            }
            default {
                if ($depth -eq 0 -and -not [char]::IsWhiteSpace($c)) {
                    throw 'The CLI returned unexpected text between JSON objects.'
                }
            }
        }
    }
    if ($depth -ne 0 -or $inString) { throw 'The CLI returned truncated JSON.' }
    return $documents.ToArray()
}

function ConvertFrom-PasswordComparisonJson {
    <#
    .SYNOPSIS
        Parse CLI JSON output into objects without echoing it on failure.
    .PARAMETER Text
        Raw stdout.
    .PARAMETER Operation
        Human-readable description used in the error message.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $true)]
        [string]$Operation
    )

    $objects = New-Object System.Collections.Generic.List[object]
    try {
        $documents = @(Split-PasswordComparisonJsonStream -Text $Text)
    }
    catch {
        throw "$Operation returned output that is not valid JSON: $($_.Exception.Message)"
    }
    foreach ($document in $documents) {
        try {
            $parsed = ConvertFrom-Json -InputObject $document -ErrorAction Stop
        }
        catch {
            # The document can hold secrets: never include it in the error.
            throw "$Operation returned output that is not valid JSON."
        }
        foreach ($entry in @($parsed | Where-Object { $null -ne $_ })) { $objects.Add($entry) }
    }
    return $objects.ToArray()
}

function Get-PasswordComparisonHash {
    <#
    .SYNOPSIS
        SHA-256 of a normalized value as hex; empty input gives ''.
    .PARAMETER Text
        Normalized value.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text
    )

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '')
    }
    finally {
        $sha.Dispose()
    }
}

function ConvertTo-PasswordComparisonText {
    <#
    .SYNOPSIS
        Normalize a value before hashing.
    .DESCRIPTION
        Exact  Line endings only (passwords).
        Trim   Line endings and surrounding whitespace (usernames, notes).
        Loose  Also lower-case, without whitespace and dashes (field values
               that a target may reformat, such as card brands or numbers).
        Totp   The base32 secret of an otpauth:// URI, steam:// value or
               bare secret, upper-case without spaces, dashes or padding.
    .PARAMETER Value
        Value to normalize.
    .PARAMETER Mode
        Exact, Trim, Loose or Totp.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Value,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Exact', 'Trim', 'Loose', 'Totp')]
        [string]$Mode
    )

    if ($null -eq $Value) { return '' }
    $text = ([string]$Value) -replace "`r`n", "`n" -replace "`r", "`n"
    switch ($Mode) {
        'Exact' { return $text }
        'Trim' { return $text.Trim() }
        'Loose' { return ($text -replace '[\s\-]', '').ToLowerInvariant() }
        'Totp' {
            $secret = $text.Trim()
            if ($secret -match '^(?i)otpauth://') {
                if ($secret -match '(?i)[?&]secret=([^&#]*)') { $secret = [System.Uri]::UnescapeDataString($Matches[1]) }
                else { return '' }
            }
            elseif ($secret -match '^(?i)steam://(.*)$') { $secret = $Matches[1] }
            return ($secret -replace '[\s=\-]', '').ToUpperInvariant()
        }
    }
}

function Get-PasswordComparisonUrlKey {
    <#
    .SYNOPSIS
        Comparable form of a URL: no scheme, no www., no trailing slash,
        lower-case; plus its host for display and matching.
    .PARAMETER Url
        URL or bare host as stored in the vault.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Url
    )

    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    $trimmed = $Url.Trim()
    $schemePattern = '^[A-Za-z][A-Za-z0-9+.\-]*://'
    $key = (($trimmed -replace $schemePattern, '') -replace '^(?i)www\.', '').TrimEnd('/').ToLowerInvariant()
    if ($key.Length -eq 0) { return $null }

    $withScheme = if ($trimmed -match $schemePattern) { $trimmed } else { "https://$trimmed" }
    $uri = $null
    $hostName = ''
    if ([System.Uri]::TryCreate($withScheme, [System.UriKind]::Absolute, [ref]$uri) -and -not [string]::IsNullOrEmpty($uri.Host)) {
        $hostName = $uri.Host.ToLowerInvariant() -replace '^www\.', ''
    }
    return [pscustomobject]@{ Key = $key; Host = $hostName }
}

function New-PasswordComparisonValueSet {
    <#
    .SYNOPSIS
        Empty lookup of value digests, one set per normalization mode.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory object only.')]
    param()

    return [pscustomobject]@{
        Trim  = New-Object 'System.Collections.Generic.HashSet[string]'
        Loose = New-Object 'System.Collections.Generic.HashSet[string]'
        Totp  = New-Object 'System.Collections.Generic.HashSet[string]'
    }
}

function Add-PasswordComparisonValue {
    <#
    .SYNOPSIS
        Add the digests of a Bitwarden value to one or more value sets.
    .PARAMETER Set
        Sets from New-PasswordComparisonValueSet.
    .PARAMETER Value
        Plaintext value; only its digests are stored.
    .PARAMETER Fragments
        Also add each line and comma-separated part, so the components of a
        1Password address can be found in one Bitwarden value.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Set,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Value,

        [Parameter(Mandatory = $false)]
        [switch]$Fragments
    )

    if ($null -eq $Value) { return }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return }

    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add($text)
    if ($Fragments) {
        foreach ($part in ($text -split "[`r`n,]")) {
            if (-not [string]::IsNullOrWhiteSpace($part) -and $part -ne $text) { $parts.Add($part) }
        }
    }
    foreach ($part in $parts) {
        foreach ($mode in 'Trim', 'Loose', 'Totp') {
            $hash = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $part -Mode $mode)
            if (-not $hash) { continue }
            foreach ($target in $Set) { [void]$target.$mode.Add($hash) }
        }
    }
}

function Test-PasswordComparisonValueSet {
    <#
    .SYNOPSIS
        Does a value set hold a 1Password field's value?
    .DESCRIPTION
        A composite value (an address) needs every component; any other value
        needs one of its digests in the field's own normalization mode, so a
        secret is never matched case- or dash-insensitively.
    .PARAMETER Field
        1Password field digest.
    .PARAMETER Set
        Set from New-PasswordComparisonValueSet.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Field,

        [Parameter(Mandatory = $true)]
        [object]$Set
    )

    if ($Field.Composite) {
        return @($Field.Hashes | Where-Object { -not $Set.Loose.Contains($_) }).Count -eq 0
    }
    return @($Field.Hashes | Where-Object { $Set.($Field.Mode).Contains($_) }).Count -gt 0
}

function Test-PasswordComparisonLabel {
    <#
    .SYNOPSIS
        Does a Bitwarden field name stand for a 1Password label: equal, or
        ending in it after a separator ("Security: PIN" for "PIN")?
    .PARAMETER NameKey
        Lower-case Bitwarden field name.
    .PARAMETER LabelKey
        Lower-case 1Password label.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$NameKey,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$LabelKey
    )

    if ($LabelKey.Length -eq 0) { return $false }
    if ($NameKey -eq $LabelKey) { return $true }
    return $NameKey.Length -gt $LabelKey.Length -and $NameKey.EndsWith($LabelKey) -and
    -not [char]::IsLetterOrDigit($NameKey[$NameKey.Length - $LabelKey.Length - 1])
}

function Get-PasswordComparisonTitleKey {
    <#
    .SYNOPSIS
        Lower-case title with collapsed whitespace, for matching.
    .PARAMETER Title
        Item title.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Title
    )

    if ($null -eq $Title) { return '' }
    return ($Title.Trim() -replace '\s+', ' ').ToLowerInvariant()
}

function Format-PasswordComparisonCategory {
    <#
    .SYNOPSIS
        Turn an op category such as CREDIT_CARD into "Credit Card".
    .PARAMETER Category
        op category.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Category
    )

    if ([string]::IsNullOrEmpty($Category)) { return '' }
    return (@($Category.ToLowerInvariant() -split '_' | Where-Object { $_ } | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) }) -join ' ')
}

function Get-PasswordComparisonSshKeyHash {
    <#
    .SYNOPSIS
        Digest of an OpenSSH public key without its comment ("type base64").
    .PARAMETER PublicKey
        Public key line.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$PublicKey
    )

    if ([string]::IsNullOrWhiteSpace($PublicKey)) { return '' }
    $tokens = @($PublicKey.Trim() -split '\s+')
    return Get-PasswordComparisonHash -Text (@($tokens | Select-Object -First 2) -join ' ')
}

function Get-PasswordComparisonNoteLine {
    <#
    .SYNOPSIS
        Digests of the non-empty, trimmed lines of a note, duplicates kept.
    .PARAMETER Notes
        Note text.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Notes
    )

    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($line in ((ConvertTo-PasswordComparisonText -Value $Notes -Mode Trim) -split "`n")) {
        $hash = Get-PasswordComparisonHash -Text $line.Trim()
        if ($hash) { $lines.Add($hash) }
    }
    return , $lines.ToArray()
}

function ConvertTo-OnePasswordComparisonDigest {
    <#
    .SYNOPSIS
        Reduce an `op item get` item to the metadata and value digests the
        comparison needs.
    .PARAMETER Item
        One item from `op item get --format json`.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Item
    )

    $category = [string]$Item.category
    $isLoginLike = $category -in @('LOGIN', 'PASSWORD')
    $sectionLabels = @{}
    foreach ($section in @($Item.sections | Where-Object { $null -ne $_ })) {
        if (-not [string]::IsNullOrWhiteSpace([string]$section.label)) { $sectionLabels[[string]$section.id] = ([string]$section.label).Trim() }
    }
    $derived = $script:PasswordComparisonDerivedFields[$category]

    $fields = New-Object System.Collections.Generic.List[object]
    $username = ''
    $password = ''
    $notes = ''
    $totp = ''
    $sshPublicKey = ''
    $sshFingerprint = ''
    $hasPasskey = ($null -ne $Item.PSObject.Properties['passkey']) -or ($null -ne $Item.PSObject.Properties['passkeys'])
    $firstOtpSeen = $false

    foreach ($field in @($Item.fields | Where-Object { $null -ne $_ })) {
        $type = [string]$field.type
        $purpose = [string]$field.purpose
        if ($type -eq 'PASSKEY' -or $null -ne $field.PSObject.Properties['passkey']) { $hasPasskey = $true }

        $value = $field.value
        if ($value -is [array]) { $value = [string]::Join(' ', @($value)) }
        $isComposite = $null -ne $value -and $value -isnot [string] -and $value -isnot [System.ValueType]
        $components = @()
        if ($isComposite) {
            $components = @($value.PSObject.Properties | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.Value) } | ForEach-Object { [string]$_.Value })
            if ($components.Count -eq 0) { continue }
        }
        elseif ([string]::IsNullOrWhiteSpace([string]$value)) { continue }

        if ($category -eq 'SSH_KEY') {
            if ([string]$field.id -eq 'public_key') { $sshPublicKey = [string]$value }
            elseif ([string]$field.id -eq 'fingerprint') { $sshFingerprint = [string]$value }
        }

        $role = 'Other'
        if ($purpose -eq 'USERNAME') { $role = 'Username'; $username = [string]$value }
        elseif ($purpose -eq 'PASSWORD') { $role = 'Password'; $password = [string]$value }
        elseif ($purpose -eq 'NOTES') { $role = 'Notes'; $notes = [string]$value }
        elseif ($type -eq 'OTP' -and $isLoginLike -and -not $firstOtpSeen) { $role = 'Totp'; $totp = [string]$value; $firstOtpSeen = $true }

        $mode = if ($type -eq 'OTP') { 'Totp' } elseif ($isComposite -or $type -in $script:PasswordComparisonLooseTypes) { 'Loose' } else { 'Trim' }
        $hashes = New-Object System.Collections.Generic.List[string]
        if ($isComposite) {
            foreach ($component in $components) { $hashes.Add((Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $component -Mode Loose))) }
        }
        else {
            $text = [string]$value
            $hashes.Add((Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $text -Mode $mode)))
            $forms = @()
            if ($type -eq 'DATE' -and $text -match '^-?\d{1,12}$') {
                $date = [System.DateTimeOffset]::FromUnixTimeSeconds([long]$text).UtcDateTime
                $forms = @('yyyy-MM-dd', 'dd-MM-yyyy', 'MM/dd/yyyy', 'dd/MM/yyyy' | ForEach-Object { $date.ToString($_, [System.Globalization.CultureInfo]::InvariantCulture) })
            }
            elseif ($type -eq 'MONTH_YEAR' -and $text -match '^(\d{4})(\d{2})$') {
                $forms = @("$($Matches[2])/$($Matches[1])", "$($Matches[2])/$($Matches[1].Substring(2))")
            }
            foreach ($form in $forms) { $hashes.Add((Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $form -Mode Loose))) }
        }
        $hashes = @($hashes | Where-Object { $_ })
        # Nothing comparable left after normalization (for example "-").
        if ($hashes.Count -eq 0) { continue }

        $sectionLabel = ''
        if ($null -ne $field.section -and $sectionLabels.ContainsKey([string]$field.section.id)) {
            $sectionLabel = $sectionLabels[[string]$field.section.id]
        }

        $label = [string]$field.label
        if ([string]::IsNullOrWhiteSpace($label)) { $label = [string]$field.id }
        $fields.Add([pscustomobject]@{
                Label     = $label.Trim()
                Section   = $sectionLabel
                Role      = $role
                Kind      = if ($type -eq 'SSHKEY') { 'SshPrivateKey' } else { 'Value' }
                Derived   = ($null -ne $derived -and [string]$field.id -in $derived)
                Composite = $isComposite
                Mode      = $mode
                Hashes    = $hashes
            })
    }

    $urls = New-Object System.Collections.Generic.List[object]
    $primaryHost = ''
    $urlEntries = @($Item.urls | Where-Object { $null -ne $_ })
    foreach ($url in (@($urlEntries | Where-Object { $_.primary -eq $true }) + @($urlEntries | Where-Object { $_.primary -ne $true }))) {
        $key = Get-PasswordComparisonUrlKey -Url ([string]$url.href)
        if ($null -eq $key) { continue }
        if ($urls.Count -eq 0) { $primaryHost = $key.Host }
        $urls.Add($key)
    }

    $state = if ([string]$Item.state -eq 'ARCHIVED') { 'ARCHIVED' } else { 'ACTIVE' }
    $title = [string]$Item.title
    $usernameKey = (ConvertTo-PasswordComparisonText -Value $username -Mode Trim).ToLowerInvariant()

    return [pscustomobject]@{
        Id                 = [string]$Item.id
        Title              = $title
        TitleKey           = Get-PasswordComparisonTitleKey -Title $title
        MatchKey           = '{0}|{1}|{2}' -f (Get-PasswordComparisonTitleKey -Title $title), (Get-PasswordComparisonHash -Text $usernameKey), $primaryHost
        Vault              = [string]$Item.vault.name
        State              = $state
        Category           = $category
        CategoryName       = Format-PasswordComparisonCategory -Category $category
        UsernameHash       = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $username -Mode Trim)
        PasswordHash       = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $password -Mode Exact)
        NotesHash          = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $notes -Mode Trim)
        NoteLines          = Get-PasswordComparisonNoteLine -Notes $notes
        TotpHash           = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $totp -Mode Totp)
        SshPublicKeyHash   = Get-PasswordComparisonSshKeyHash -PublicKey $sshPublicKey
        SshFingerprintHash = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $sshFingerprint -Mode Trim)
        Urls               = $urls.ToArray()
        Fields             = $fields.ToArray()
        TagCount           = @($Item.tags | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count
        FileCount          = @($Item.files | Where-Object { $null -ne $_ }).Count
        HasPasskey         = $hasPasskey
    }
}

function ConvertTo-BitwardenComparisonDigest {
    <#
    .SYNOPSIS
        Reduce a `bw list items` item to the metadata and value digests the
        comparison needs.
    .DESCRIPTION
        Values in native properties (login, card, identity, SSH key, URIs,
        plain note lines) go into one lookup. Custom fields and "label: value"
        note lines stay tied to their label, so a value under one label never
        satisfies a 1Password field with another label.
    .PARAMETER Item
        One item from `bw list items`.
    .PARAMETER FolderName
        Folder id -> name.
    .PARAMETER Archived
        The item came from `bw list items --archived`.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Item,

        [Parameter(Mandatory = $false)]
        [hashtable]$FolderName = @{},

        [Parameter(Mandatory = $false)]
        [switch]$Archived
    )

    $typeId = [int]$Item.type
    $typeName = $script:PasswordComparisonBitwardenTypes[$typeId]
    if (-not $typeName) { $typeName = "Type$typeId" }

    # Whole values and their line/comma fragments are kept apart: fragments
    # only ever match the components of a composite 1Password value.
    $native = New-PasswordComparisonValueSet
    $nativeParts = New-PasswordComparisonValueSet
    $all = New-PasswordComparisonValueSet
    $labeled = New-Object System.Collections.Generic.List[object]
    $addNative = {
        param([object]$Value)
        Add-PasswordComparisonValue -Set $native, $all -Value $Value
        Add-PasswordComparisonValue -Set $nativeParts -Value $Value -Fragments
    }
    $addLabeled = {
        param([string]$Name, [object]$Value)
        $whole = New-PasswordComparisonValueSet
        $parts = New-PasswordComparisonValueSet
        Add-PasswordComparisonValue -Set $whole, $all -Value $Value
        Add-PasswordComparisonValue -Set $parts -Value $Value -Fragments
        $labeled.Add([pscustomobject]@{ NameKey = $Name.Trim().ToLowerInvariant(); Whole = $whole; Parts = $parts })
    }

    $login = $Item.login
    $username = ''
    $password = ''
    $totp = ''
    $uriKeys = New-Object System.Collections.Generic.List[string]
    $primaryHost = ''
    $passkeys = 0
    if ($null -ne $login) {
        $username = [string]$login.username
        $password = [string]$login.password
        $totp = [string]$login.totp
        foreach ($value in @($username, $password, $totp)) { & $addNative $value }
        foreach ($uri in @($login.uris | Where-Object { $null -ne $_ })) {
            $key = Get-PasswordComparisonUrlKey -Url ([string]$uri.uri)
            if ($null -eq $key) { continue }
            if ($uriKeys.Count -eq 0) { $primaryHost = $key.Host }
            $uriKeys.Add($key.Key)
            & $addNative ([string]$uri.uri)
        }
        $passkeys = @($login.fido2Credentials | Where-Object { $null -ne $_ }).Count
    }

    foreach ($property in 'card', 'identity', 'sshKey', 'bankAccount', 'driversLicense', 'passport') {
        $section = $Item.$property
        if ($null -eq $section) { continue }
        foreach ($entry in $section.PSObject.Properties) { & $addNative $entry.Value }
    }
    $card = $Item.card
    if ($null -ne $card -and -not [string]::IsNullOrWhiteSpace([string]$card.expYear) -and -not [string]::IsNullOrWhiteSpace([string]$card.expMonth)) {
        $year = ([string]$card.expYear).Trim()
        if ($year.Length -eq 2) { $year = "20$year" }
        $month = ([string]$card.expMonth).Trim().PadLeft(2, '0')
        & $addNative "$year$month"
        & $addNative "$month/$year"
    }

    foreach ($field in @($Item.fields | Where-Object { $null -ne $_ })) {
        # A linked field (type 3) only points at a native property such as the
        # login username, which is already indexed; it holds no value itself.
        if ([int]$field.type -eq 3 -or ($null -ne $field.PSObject.Properties['linkedId'] -and $null -ne $field.linkedId -and $null -eq $field.value)) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$field.name)) { & $addNative $field.value }
        else { & $addLabeled ([string]$field.name) $field.value }
    }

    $notes = [string]$Item.notes
    Add-PasswordComparisonValue -Set $native, $all -Value $notes
    foreach ($line in ((ConvertTo-PasswordComparisonText -Value $notes -Mode Trim) -split "`n")) {
        # "label: value" lines, as some importers write extra fields into
        # notes. The label may hold colons itself ("Security: PIN: 1234") and
        # so may the value, so index the split at each of the first colons.
        $isLabeled = $false
        $colon = -1
        for ($split = 0; $split -lt 3; $split++) {
            $colon = $line.IndexOf(':', $colon + 1)
            if ($colon -le 0) { break }
            $name = $line.Substring(0, $colon).Trim()
            $value = $line.Substring($colon + 1).Trim()
            if ($name.Length -eq 0 -or $name.Length -gt 100 -or $value.Length -eq 0 -or $value.StartsWith('//')) { continue }
            & $addLabeled $name $value
            $isLabeled = $true
        }
        if ($isLabeled) { Add-PasswordComparisonValue -Set $native, $all -Value $line }
        else { & $addNative $line }
    }

    $folder = '(none)'
    $folderId = [string]$Item.folderId
    if (-not [string]::IsNullOrEmpty($folderId) -and $FolderName.ContainsKey($folderId)) { $folder = $FolderName[$folderId] }
    elseif (-not [string]::IsNullOrEmpty([string]$Item.organizationId)) { $folder = '(organization)' }

    $name = [string]$Item.name
    $usernameKey = (ConvertTo-PasswordComparisonText -Value $username -Mode Trim).ToLowerInvariant()
    $isArchived = $Archived.IsPresent -or ($null -ne $Item.PSObject.Properties['archivedDate'] -and -not [string]::IsNullOrEmpty([string]$Item.archivedDate))
    $sshKey = $Item.sshKey

    return [pscustomobject]@{
        Id                 = [string]$Item.id
        Name               = $name
        TitleKey           = Get-PasswordComparisonTitleKey -Title $name
        MatchKey           = '{0}|{1}|{2}' -f (Get-PasswordComparisonTitleKey -Title $name), (Get-PasswordComparisonHash -Text $usernameKey), $primaryHost
        TypeName           = $typeName
        Folder             = $folder
        Archived           = [bool]$isArchived
        UsernameHash       = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $username -Mode Trim)
        PasswordHash       = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $password -Mode Exact)
        TotpHash           = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $totp -Mode Totp)
        NotesHash          = Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $notes -Mode Trim)
        NoteLines          = Get-PasswordComparisonNoteLine -Notes $notes
        UriKeys            = $uriKeys.ToArray()
        Native             = $native
        NativeParts        = $nativeParts
        Labeled            = $labeled.ToArray()
        All                = $all
        PasskeyCount       = $passkeys
        AttachmentCount    = @($Item.attachments | Where-Object { $null -ne $_ }).Count
        HasSshKey          = ($null -ne $sshKey -and -not [string]::IsNullOrWhiteSpace([string]$sshKey.privateKey))
        SshPublicKeyHash   = if ($null -ne $sshKey) { Get-PasswordComparisonSshKeyHash -PublicKey ([string]$sshKey.publicKey) } else { '' }
        SshFingerprintHash = if ($null -ne $sshKey) { Get-PasswordComparisonHash -Text (ConvertTo-PasswordComparisonText -Value $sshKey.keyFingerprint -Mode Trim) } else { '' }
    }
}

function Get-PasswordComparisonScore {
    <#
    .SYNOPSIS
        How well a Bitwarden candidate fits a 1Password item, to break ties.
    .PARAMETER OpItem
        1Password digest.
    .PARAMETER Bitwarden
        Bitwarden digest.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$OpItem,

        [Parameter(Mandatory = $true)]
        [object]$Bitwarden
    )

    $score = 0
    if ($OpItem.PasswordHash -and $OpItem.PasswordHash -eq $Bitwarden.PasswordHash) { $score += 8 }
    if ($OpItem.UsernameHash -and $OpItem.UsernameHash -eq $Bitwarden.UsernameHash) { $score += 4 }
    if ($OpItem.TotpHash -and $OpItem.TotpHash -eq $Bitwarden.TotpHash) { $score += 4 }
    if ($OpItem.SshPublicKeyHash -and $OpItem.SshPublicKeyHash -eq $Bitwarden.SshPublicKeyHash) { $score += 8 }
    if ($OpItem.NotesHash -and $OpItem.NotesHash -eq $Bitwarden.NotesHash) { $score += 2 }
    foreach ($url in $OpItem.Urls) {
        if ($url.Key -in $Bitwarden.UriKeys) { $score += 1; break }
    }
    # Field values anywhere on the candidate, so same-title cards, identities
    # or notes pair up by their content.
    foreach ($field in $OpItem.Fields) {
        if ($field.Role -eq 'Other' -and (Test-PasswordComparisonValueSet -Field $field -Set $Bitwarden.All)) { $score += 2 }
    }
    $expected = $script:PasswordComparisonExpectedTypes[$OpItem.Category]
    if ($expected -and $Bitwarden.TypeName -in $expected) { $score += 1 }
    if (($OpItem.State -eq 'ARCHIVED') -eq $Bitwarden.Archived) { $score += 1 }
    return $score
}

function Find-PasswordComparisonMatch {
    <#
    .SYNOPSIS
        Pair 1Password items with Bitwarden items.
    .DESCRIPTION
        Pass 1 pairs on title + primary username + first URL host; pass 2
        pairs the rest on title alone. When several items share a key, each
        1Password item takes the remaining candidate with the best value
        overlap and the pair is marked ambiguous.
    .PARAMETER OpItem
        1Password digests.
    .PARAMETER Bitwarden
        Bitwarden digests.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$OpItem,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Bitwarden
    )

    $used = New-Object bool[] $Bitwarden.Count
    $pairs = New-Object 'object[]' $OpItem.Count

    foreach ($pass in @(
            @{ Property = 'MatchKey'; Name = 'title+username+host' },
            @{ Property = 'TitleKey'; Name = 'title' })) {
        $property = $pass.Property
        $bwIndex = @{}
        for ($j = 0; $j -lt $Bitwarden.Count; $j++) {
            if ($used[$j]) { continue }
            $key = [string]$Bitwarden[$j].$property
            if (-not $bwIndex.ContainsKey($key)) { $bwIndex[$key] = New-Object System.Collections.Generic.List[int] }
            $bwIndex[$key].Add($j)
        }
        $oneCount = @{}
        for ($i = 0; $i -lt $OpItem.Count; $i++) {
            if ($null -ne $pairs[$i]) { continue }
            $key = [string]$OpItem[$i].$property
            $oneCount[$key] = 1 + [int]$oneCount[$key]
        }

        for ($i = 0; $i -lt $OpItem.Count; $i++) {
            if ($null -ne $pairs[$i]) { continue }
            $one = $OpItem[$i]
            $key = [string]$one.$property
            if (-not $bwIndex.ContainsKey($key)) { continue }
            $best = -1
            $bestScore = -1
            foreach ($j in $bwIndex[$key]) {
                if ($used[$j]) { continue }
                $score = Get-PasswordComparisonScore -OpItem $one -Bitwarden $Bitwarden[$j]
                if ($score -gt $bestScore) { $best = $j; $bestScore = $score }
            }
            if ($best -lt 0) { continue }
            $used[$best] = $true
            $pairs[$i] = [pscustomobject]@{
                OnePassword        = $one
                Bitwarden          = $Bitwarden[$best]
                MatchedBy          = $pass.Name
                OnePasswordSharing = [int]$oneCount[$key]
                BitwardenSharing   = $bwIndex[$key].Count
            }
        }
    }

    $unmatched = New-Object System.Collections.Generic.List[object]
    for ($j = 0; $j -lt $Bitwarden.Count; $j++) {
        if (-not $used[$j]) { $unmatched.Add($Bitwarden[$j]) }
    }
    return [pscustomobject]@{
        Pairs              = $pairs
        UnmatchedBitwarden = $unmatched.ToArray()
    }
}

function New-PasswordComparisonFinding {
    <#
    .SYNOPSIS
        Build one finding row.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory object only.')]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Finding,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Detail = '',

        [Parameter(Mandatory = $false)]
        [object]$OpItem,

        [Parameter(Mandatory = $false)]
        [object]$Bitwarden,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MatchedBy = '',

        [Parameter(Mandatory = $false)]
        [string]$Severity
    )

    if (-not $Severity) { $Severity = $script:PasswordComparisonSeverity[$Finding] }
    return [pscustomobject]@{
        PSTypeName      = 'DotfilesHelpers.PasswordComparisonFinding'
        Severity        = $Severity
        Finding         = $Finding
        Title           = if ($OpItem) { $OpItem.Title } elseif ($Bitwarden) { $Bitwarden.Name } else { '' }
        Vault           = if ($OpItem) { $OpItem.Vault } else { '' }
        State           = if ($OpItem) { $OpItem.State } else { '' }
        Category        = if ($OpItem) { $OpItem.CategoryName } else { '' }
        BitwardenType   = if ($Bitwarden) { $Bitwarden.TypeName } else { '' }
        BitwardenFolder = if ($Bitwarden) { $Bitwarden.Folder } else { '' }
        Detail          = $Detail
        MatchedBy       = $MatchedBy
        OnePasswordId   = if ($OpItem) { $OpItem.Id } else { '' }
        BitwardenId     = if ($Bitwarden) { $Bitwarden.Id } else { '' }
    }
}

function Test-PasswordComparisonField {
    <#
    .SYNOPSIS
        Is a 1Password field present in the Bitwarden item?
    .DESCRIPTION
        Bitwarden fields and "label: value" note lines for the same label are
        checked first: section-qualified names ("Security: PIN") before plain
        ones ("PIN"). If any exist, the value must be in one of them; a match
        elsewhere does not override a conflicting same-label field. Without a
        same-label field, the value may sit in a native Bitwarden property
        (card, identity, SSH key, URI, plain note line) or in a field whose
        label matches no 1Password field (a renamed label).

        Returns Field, Present, Differs or Missing.
    .PARAMETER Field
        1Password field digest.
    .PARAMETER Bitwarden
        Bitwarden item digest.
    .PARAMETER Orphans
        Values of Bitwarden fields whose label matches no 1Password field.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Field,

        [Parameter(Mandatory = $true)]
        [object]$Bitwarden,

        [Parameter(Mandatory = $false)]
        [object]$Orphans
    )

    $labelKey = $Field.Label.ToLowerInvariant()
    $sectionKey = $Field.Section.ToLowerInvariant()
    $named = @()
    if ($sectionKey) {
        # The whole name must be section, separator(s), label: "Home: PIN"
        # qualifies for Home > PIN, "Homework: PIN" does not.
        $named = @($Bitwarden.Labeled | Where-Object {
                $middle = $_.NameKey.Length - $sectionKey.Length - $labelKey.Length
                $middle -gt 0 -and $_.NameKey.StartsWith($sectionKey) -and $_.NameKey.EndsWith($labelKey) -and
                $_.NameKey.Substring($sectionKey.Length, $middle) -match '^[^\p{L}\p{N}]+$'
            })
    }
    if ($named.Count -eq 0) {
        $named = @($Bitwarden.Labeled | Where-Object { Test-PasswordComparisonLabel -NameKey $_.NameKey -LabelKey $labelKey })
    }

    if ($named.Count -gt 0) {
        foreach ($entry in $named) {
            $set = if ($Field.Composite) { $entry.Parts } else { $entry.Whole }
            if (Test-PasswordComparisonValueSet -Field $Field -Set $set) { return 'Field' }
        }
        return 'Differs'
    }
    # Fragments (line/comma parts) only count for composite values.
    $native = if ($Field.Composite) { $Bitwarden.NativeParts } else { $Bitwarden.Native }
    if (Test-PasswordComparisonValueSet -Field $Field -Set $native) { return 'Present' }
    if ($null -ne $Orphans) {
        $orphanSet = if ($Field.Composite) { $Orphans.Parts } else { $Orphans.Whole }
        if (Test-PasswordComparisonValueSet -Field $Field -Set $orphanSet) { return 'Present' }
    }
    return 'Missing'
}

function Get-PasswordComparisonPairFinding {
    <#
    .SYNOPSIS
        Compare one paired 1Password and Bitwarden item.
    .PARAMETER Pair
        Pair from Find-PasswordComparisonMatch.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Pair
    )

    $one = $Pair.OnePassword
    $bw = $Pair.Bitwarden
    $by = $Pair.MatchedBy
    $findings = New-Object System.Collections.Generic.List[object]
    $add = {
        param($Finding, $Detail, $Severity)
        $findings.Add((New-PasswordComparisonFinding -Finding $Finding -Detail $Detail -OpItem $one -Bitwarden $bw -MatchedBy $by -Severity $Severity))
    }

    if ($Pair.OnePasswordSharing -gt 1 -or $Pair.BitwardenSharing -gt 1) {
        & $add 'AmbiguousMatch' ("{0} 1Password and {1} Bitwarden item(s) share this {2}; paired by best value overlap, check by hand" -f $Pair.OnePasswordSharing, $Pair.BitwardenSharing, $by) $null
    }

    $expected = $script:PasswordComparisonExpectedTypes[$one.Category]
    if ($expected) {
        if ($bw.TypeName -notin $expected) {
            & $add 'TypeMapped' ("{0} became {1}; expected {2}" -f $one.CategoryName, $bw.TypeName, ($expected -join ' or ')) $null
        }
    }
    else {
        & $add 'TypeMapped' ("{0} has no Bitwarden equivalent; imported as {1}" -f $one.CategoryName, $bw.TypeName) 'Info'
    }

    $isLogin = $bw.TypeName -eq 'Login'
    if ($isLogin) {
        if ($one.UsernameHash -ne $bw.UsernameHash) {
            & $add 'UsernameDiffers' $(if (-not $bw.UsernameHash) { 'username missing in Bitwarden' } elseif (-not $one.UsernameHash) { 'Bitwarden has a username, 1Password has none' } else { 'username differs' }) $null
        }
        if ($one.PasswordHash -ne $bw.PasswordHash) {
            & $add 'PasswordDiffers' $(if (-not $bw.PasswordHash) { 'password missing in Bitwarden' } elseif (-not $one.PasswordHash) { 'Bitwarden has a password, 1Password has none' } else { 'password differs' }) $null
        }
        if ($one.TotpHash) {
            if (-not $bw.TotpHash) { & $add 'TotpMissing' 'one-time password secret missing in Bitwarden' $null }
            elseif ($one.TotpHash -ne $bw.TotpHash) { & $add 'TotpDiffers' 'one-time password secret differs' $null }
        }
    }

    if ($one.NotesHash -ne $bw.NotesHash) {
        # Count line digests so a removed duplicate line still counts as lost.
        $available = @{}
        foreach ($line in $bw.NoteLines) { $available[$line] = 1 + [int]$available[$line] }
        $lost = 0
        foreach ($line in $one.NoteLines) {
            if ([int]$available[$line] -gt 0) { $available[$line] = [int]$available[$line] - 1 }
            else { $lost++ }
        }
        if (-not $one.NotesHash) {
            & $add 'NotesDiffer' 'Bitwarden has notes, 1Password has none (extra fields may have been written there)' 'Info'
        }
        elseif (-not $bw.NotesHash) {
            & $add 'NotesDiffer' 'notes missing in Bitwarden' $null
        }
        elseif ($lost -eq 0) {
            & $add 'NotesDiffer' 'Bitwarden notes contain the 1Password notes plus extra lines' 'Info'
        }
        else {
            & $add 'NotesDiffer' 'notes differ' $null
        }
    }

    $missingUrls = @($one.Urls | Where-Object { $_.Key -notin $bw.UriKeys })
    if ($missingUrls.Count -gt 0) {
        $hosts = @($missingUrls | ForEach-Object { if ($_.Host) { $_.Host } else { '(no host)' } } | Select-Object -Unique)
        & $add 'UrlsMissing' ("{0} of {1} URL(s) missing: {2}" -f $missingUrls.Count, $one.Urls.Count, ($hosts -join ', ')) $null
    }

    # The same SSH key when the public key (or else the fingerprint) matches;
    # the private key itself may be stored in another format.
    $sameSshKey = $null
    if ($bw.HasSshKey) {
        if ($one.SshPublicKeyHash -and $bw.SshPublicKeyHash) { $sameSshKey = $one.SshPublicKeyHash -eq $bw.SshPublicKeyHash }
        elseif ($one.SshFingerprintHash -and $bw.SshFingerprintHash) { $sameSshKey = $one.SshFingerprintHash -eq $bw.SshFingerprintHash }
    }

    # Bitwarden fields whose label matches no 1Password field: a renamed label.
    $labelKeys = @($one.Fields | ForEach-Object { $_.Label.ToLowerInvariant() } | Select-Object -Unique)
    $orphans = [pscustomobject]@{ Whole = New-PasswordComparisonValueSet; Parts = New-PasswordComparisonValueSet }
    foreach ($entry in $bw.Labeled) {
        $nameKey = $entry.NameKey
        if (@($labelKeys | Where-Object { Test-PasswordComparisonLabel -NameKey $nameKey -LabelKey $_ }).Count -gt 0) { continue }
        foreach ($mode in 'Trim', 'Loose', 'Totp') {
            $orphans.Whole.$mode.UnionWith($entry.Whole.$mode)
            $orphans.Parts.$mode.UnionWith($entry.Parts.$mode)
        }
    }

    $missingFields = New-Object System.Collections.Generic.List[string]
    $differentFields = New-Object System.Collections.Generic.List[string]
    # Sections whose fields became Bitwarden custom fields (or did not
    # arrive); fields absorbed into native properties do not need a section.
    $customSections = New-Object System.Collections.Generic.List[string]
    foreach ($field in $one.Fields) {
        if ($field.Derived -or $field.Role -eq 'Notes') { continue }
        if ($isLogin -and $field.Role -in @('Username', 'Password', 'Totp')) { continue }
        $label = if ($field.Section) { "$($field.Section) > $($field.Label)" } else { $field.Label }
        if ($field.Kind -eq 'SshPrivateKey' -and $null -ne $sameSshKey) {
            if (-not $sameSshKey) { $differentFields.Add($label) }
            continue
        }
        $status = Test-PasswordComparisonField -Field $field -Bitwarden $bw -Orphans $orphans
        switch ($status) {
            'Missing' { $missingFields.Add($label) }
            'Differs' { $differentFields.Add($label) }
        }
        if ($status -ne 'Present' -and $field.Section -and -not $customSections.Contains($field.Section)) { $customSections.Add($field.Section) }
    }
    if ($missingFields.Count -gt 0) {
        & $add 'FieldMissing' ("{0} field(s) missing: {1}" -f $missingFields.Count, ($missingFields -join ', ')) $null
    }
    if ($differentFields.Count -gt 0) {
        & $add 'FieldValueDiffers' ("{0} field value(s) differ: {1}" -f $differentFields.Count, ($differentFields -join ', ')) $null
    }

    $lostSections = @($customSections | Where-Object {
            $sectionKey = $_.ToLowerInvariant()
            @($bw.Labeled | Where-Object { $_.NameKey.Contains($sectionKey) }).Count -eq 0
        })
    if ($lostSections.Count -gt 0) {
        & $add 'SectionsFlattened' ("section name(s) not kept: {0}" -f ($lostSections -join ', ')) $null
    }

    if ($one.HasPasskey -and $bw.PasskeyCount -eq 0) {
        & $add 'PasskeyMissing' 'passkey missing in Bitwarden' $null
    }

    if ($one.FileCount -gt $bw.AttachmentCount) {
        & $add 'AttachmentsMissing' ("{0} of {1} file(s) not transferred" -f ($one.FileCount - $bw.AttachmentCount), $one.FileCount) $null
    }

    if (($one.State -eq 'ARCHIVED') -ne $bw.Archived) {
        & $add 'ArchiveStateDiffers' $(if ($bw.Archived) { 'archived in Bitwarden, active in 1Password' } else { 'archived in 1Password, active in Bitwarden' }) $null
    }

    if ($one.TagCount -gt 0) {
        & $add 'TagsLost' ("{0} tag(s) not kept; Bitwarden has no tags" -f $one.TagCount) $null
    }

    return $findings.ToArray()
}

function Get-OnePasswordComparisonItem {
    <#
    .SYNOPSIS
        Read every 1Password item, archived ones included, in memory.
    .DESCRIPTION
        One `op item list --include-archive`, then batches of that list piped
        into `op item get -`. The first call triggers the 1Password approval;
        the rest reuse it. Every call's exit code and output shape is checked.
    .PARAMETER OpPath
        Path of the op executable.
    .PARAMETER BatchSize
        Items per `op item get -` call.
    .PARAMETER TimeoutSeconds
        Per op call.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpPath,

        [Parameter(Mandatory = $false)]
        [int]$BatchSize = 250,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSeconds = 600
    )

    $version = (Invoke-PasswordComparisonCli -Tool op -Path $OpPath -Arguments @('--version') -Operation 'op --version' -TimeoutSeconds 60).Trim()
    if ($version -notmatch '^(\d+)\.(\d+)') {
        throw "Could not read the op version (got '$($version.Substring(0, [math]::Min(40, $version.Length)))')."
    }
    if ([int]$Matches[1] -lt 2) {
        throw "op $version is too old; install 1Password CLI 2.x from https://developer.1password.com/docs/cli/get-started/."
    }

    Write-Progress -Activity 'Reading 1Password' -Status 'Listing items (approve the 1Password prompt if asked)'
    $listJson = Invoke-PasswordComparisonCli -Tool op -Path $OpPath -Arguments @('item', 'list', '--include-archive', '--format', 'json') -Operation 'Listing 1Password items (op item list)' -TimeoutSeconds $TimeoutSeconds
    $summaries = @(ConvertFrom-PasswordComparisonJson -Text $listJson -Operation 'op item list')
    if ($summaries.Count -eq 0) { throw 'op item list returned no items. Check that the right 1Password account is signed in.' }
    foreach ($summary in $summaries) {
        if ([string]::IsNullOrWhiteSpace([string]$summary.id)) { throw 'op item list returned an item without an id.' }
    }

    $items = New-Object System.Collections.Generic.List[object]
    for ($offset = 0; $offset -lt $summaries.Count; $offset += $BatchSize) {
        $batch = @($summaries[$offset..([math]::Min($offset + $BatchSize, $summaries.Count) - 1)])
        Write-Progress -Activity 'Reading 1Password' -Status ("Items {0}-{1} of {2}" -f ($offset + 1), ($offset + $batch.Count), $summaries.Count) -PercentComplete ([int]($offset * 100 / $summaries.Count))

        # The list entries (ids, titles, vaults, websites; no secrets) go in on stdin.
        $inputJson = ConvertTo-Json -InputObject $batch -Depth 10 -Compress
        $getArgs = @('item', 'get', '-', '--include-archive', '--format', 'json')
        $itemsJson = Invoke-PasswordComparisonCli -Tool op -Path $OpPath -Arguments $getArgs -InputText $inputJson -Operation ("Reading 1Password items {0}-{1} (op item get -)" -f ($offset + 1), ($offset + $batch.Count)) -TimeoutSeconds $TimeoutSeconds
        $fullItems = @(ConvertFrom-PasswordComparisonJson -Text $itemsJson -Operation 'op item get')

        $returnedIds = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($item in $fullItems) {
            if ([string]::IsNullOrWhiteSpace([string]$item.id) -or [string]::IsNullOrWhiteSpace([string]$item.category)) {
                throw 'op item get returned an item without an id or category.'
            }
            [void]$returnedIds.Add([string]$item.id)
            $items.Add($item)
        }
        $missing = @($batch | Where-Object { -not $returnedIds.Contains([string]$_.id) })
        if ($missing.Count -gt 0) {
            throw "op item get returned $($fullItems.Count) of $($batch.Count) item(s); $($missing.Count) missing. Update the 1Password CLI and run again."
        }
    }
    Write-Progress -Activity 'Reading 1Password' -Completed
    return $items.ToArray()
}

function Get-BitwardenComparisonItem {
    <#
    .SYNOPSIS
        Read every Bitwarden item and folder with bw, in memory.
    .DESCRIPTION
        Needs an unlocked session in $env:BW_SESSION. Runs `bw status`,
        `bw sync`, `bw list items`, `bw list items --archived` and
        `bw list folders`, checking every exit code and output shape.
    .PARAMETER BwPath
        Path of the bw executable.
    .PARAMETER ServerUrl
        When set, the server bw is configured for must start with this URL.
    .PARAMETER TimeoutSeconds
        Per bw call.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BwPath,

        [Parameter(Mandatory = $false)]
        [string]$ServerUrl,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSeconds = 600
    )

    if ([string]::IsNullOrWhiteSpace($env:BW_SESSION)) {
        throw 'BW_SESSION is not set. Run ''bw config server https://vault.<domain>'', ''bw login'' and ''$env:BW_SESSION = bw unlock --raw'' in this session first.'
    }

    Write-Progress -Activity 'Reading Bitwarden' -Status 'Checking the session'
    $statusJson = Invoke-PasswordComparisonCli -Tool bw -Path $BwPath -Arguments @('status', '--nointeraction') -Operation 'Checking the Bitwarden session (bw status)' -TimeoutSeconds $TimeoutSeconds
    $status = @(ConvertFrom-PasswordComparisonJson -Text $statusJson -Operation 'bw status')
    if ($status.Count -ne 1 -or $null -eq $status[0].PSObject.Properties['status']) {
        throw 'bw status returned an unexpected shape. Update the Bitwarden CLI.'
    }
    switch ([string]$status[0].status) {
        'unlocked' { }
        'locked' { throw 'The Bitwarden vault is locked: BW_SESSION is expired or wrong. Run ''$env:BW_SESSION = bw unlock --raw'' and try again.' }
        'unauthenticated' { throw 'bw is not logged in. Run ''bw config server https://vault.<domain>'', ''bw login'' and ''$env:BW_SESSION = bw unlock --raw''.' }
        default { throw "bw status reports '$($status[0].status)'; expected 'unlocked'." }
    }
    $server = [string]$status[0].serverUrl
    if ($ServerUrl -and -not [string]::Equals($server.Trim().TrimEnd('/'), $ServerUrl.Trim().TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "bw is configured for '$server', not '$ServerUrl'. Run 'bw logout', 'bw config server $ServerUrl' and log in again."
    }

    Write-Progress -Activity 'Reading Bitwarden' -Status 'Syncing (bw sync)'
    [void](Invoke-PasswordComparisonCli -Tool bw -Path $BwPath -Arguments @('sync', '--nointeraction') -Operation 'Syncing Bitwarden (bw sync)' -TimeoutSeconds $TimeoutSeconds)

    Write-Progress -Activity 'Reading Bitwarden' -Status 'Listing items'
    $itemsJson = Invoke-PasswordComparisonCli -Tool bw -Path $BwPath -Arguments @('list', 'items', '--nointeraction') -Operation 'Listing Bitwarden items (bw list items)' -TimeoutSeconds $TimeoutSeconds
    $active = @(ConvertFrom-PasswordComparisonJson -Text $itemsJson -Operation 'bw list items')

    # `--archived` lists only archived items. An older bw rejects the option;
    # bw ignores it when archiving is unavailable and lists active items again.
    $archived = @()
    try {
        $archivedJson = Invoke-PasswordComparisonCli -Tool bw -Path $BwPath -Arguments @('list', 'items', '--archived', '--nointeraction') -Operation 'Listing archived Bitwarden items (bw list items --archived)' -TimeoutSeconds $TimeoutSeconds
        $archived = @(ConvertFrom-PasswordComparisonJson -Text $archivedJson -Operation 'bw list items --archived')
    }
    catch {
        if ($_.Exception.Message -notmatch '(?i)unknown option') { throw }
        Write-Warning 'This bw version cannot list archived items; archived Bitwarden items are not included. Update the Bitwarden CLI.'
    }

    foreach ($item in @($active + $archived)) {
        if ([string]::IsNullOrWhiteSpace([string]$item.id) -or $null -eq $item.PSObject.Properties['type'] -or $null -eq $item.PSObject.Properties['name']) {
            throw 'bw list items returned an item without an id, type or name. Update the Bitwarden CLI.'
        }
    }
    $activeIds = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($item in $active) { [void]$activeIds.Add([string]$item.id) }
    $archivedOnly = @($archived | Where-Object { -not $activeIds.Contains([string]$_.id) })

    $foldersJson = Invoke-PasswordComparisonCli -Tool bw -Path $BwPath -Arguments @('list', 'folders', '--nointeraction') -Operation 'Listing Bitwarden folders (bw list folders)' -TimeoutSeconds $TimeoutSeconds
    $folderNames = @{}
    foreach ($folder in @(ConvertFrom-PasswordComparisonJson -Text $foldersJson -Operation 'bw list folders')) {
        if ([string]::IsNullOrEmpty([string]$folder.id)) { continue }
        $folderNames[[string]$folder.id] = [string]$folder.name
    }
    Write-Progress -Activity 'Reading Bitwarden' -Completed

    return [pscustomobject]@{
        ServerUrl     = $server
        Items         = $active
        ArchivedItems = $archivedOnly
        FolderNames   = $folderNames
    }
}

function Compare-PasswordMigration {
    <#
    .SYNOPSIS
        After a 1Password -> Bitwarden import, list what did not arrive or
        differs, item by item.
    .DESCRIPTION
        Reads every 1Password item (archived included) with op and every
        Bitwarden item and folder with bw, in memory only. Pairs items on
        title + primary username + first URL host, then on title alone, and
        outputs one object per finding:

          MissingItem             No Bitwarden item matches.
          PasswordDiffers, UsernameDiffers, TotpMissing, TotpDiffers
          PasskeyMissing          Only when op exposes the passkey.
          AmbiguousMatch          Several items share the key; check by hand.
          UrlsMissing, FieldMissing, FieldValueDiffers, NotesDiffer
          AttachmentsMissing      Files or documents not transferred.
          TypeMapped              Category became another Bitwarden type.
          ArchiveStateDiffers     Archived on one side only.
          SectionsFlattened, TagsLost
          FolderMapping           One row per 1Password vault -> folder pair.
          UnmatchedBitwardenItem  Bitwarden items with no 1Password match.

        Values are compared as SHA-256 digests of normalized text and never
        printed; findings only say 'differs' or 'missing' and name labels,
        hosts and counts. A summary per finding type is printed at the end.
        Nothing in either vault is changed.

        Before running: 'bw config server https://vault.<domain>', 'bw login',
        then '$env:BW_SESSION = bw unlock --raw'. The 1Password app asks to
        approve op once.
    .PARAMETER ServerUrl
        Optional. Fail unless bw is configured for this server, for example
        https://vault.example.com.
    .PARAMETER BatchSize
        Items per `op item get -` call.
    .PARAMETER TimeoutSeconds
        Per op or bw call, including the time to approve the 1Password prompt.
    .PARAMETER NoSummary
        Do not print the summary.
    .EXAMPLE
        $f = Compare-PasswordMigration -ServerUrl "https://vault.$env:DOMAINNAME"
        $f | Where-Object Severity -eq 'Error' | Format-Table Finding, Title, Vault, State, Detail -AutoSize
    .EXAMPLE
        Compare-PasswordMigration | Where-Object Finding -eq 'MissingItem'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject], [object[]])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The summary is for the person running the check; findings go to the pipeline.')]
    param(
        [Parameter(Mandatory = $false)]
        [ValidatePattern('^https?://')]
        [string]$ServerUrl,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1000)]
        [int]$BatchSize = 250,

        [Parameter(Mandatory = $false)]
        [ValidateRange(10, 86400)]
        [int]$TimeoutSeconds = 600,

        [Parameter(Mandatory = $false)]
        [switch]$NoSummary
    )

    $ErrorActionPreference = 'Stop'

    # Fail fast on the Bitwarden session before 1Password asks for approval.
    if ([string]::IsNullOrWhiteSpace($env:BW_SESSION)) {
        throw 'BW_SESSION is not set. Run ''bw config server https://vault.<domain>'', ''bw login'' and ''$env:BW_SESSION = bw unlock --raw'' in this session first.'
    }
    $bwPath = Get-PasswordComparisonCliPath -Tool bw
    $opPath = Get-PasswordComparisonCliPath -Tool op

    $bitwarden = Get-BitwardenComparisonItem -BwPath $bwPath -ServerUrl $ServerUrl -TimeoutSeconds $TimeoutSeconds
    $opItems = @(Get-OnePasswordComparisonItem -OpPath $opPath -BatchSize $BatchSize -TimeoutSeconds $TimeoutSeconds)

    $bwDigests = New-Object System.Collections.Generic.List[object]
    foreach ($item in $bitwarden.Items) { $bwDigests.Add((ConvertTo-BitwardenComparisonDigest -Item $item -FolderName $bitwarden.FolderNames)) }
    foreach ($item in $bitwarden.ArchivedItems) { $bwDigests.Add((ConvertTo-BitwardenComparisonDigest -Item $item -FolderName $bitwarden.FolderNames -Archived)) }

    $opDigests = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($item in $opItems) {
        $index++
        if ($index % 25 -eq 1) {
            Write-Progress -Activity 'Preparing 1Password items' -Status "$index of $($opItems.Count)" -PercentComplete ([int](($index - 1) * 100 / [math]::Max(1, $opItems.Count)))
        }
        $opDigests.Add((ConvertTo-OnePasswordComparisonDigest -Item $item))
    }
    Write-Progress -Activity 'Preparing 1Password items' -Completed

    $match = Find-PasswordComparisonMatch -OpItem $opDigests.ToArray() -Bitwarden $bwDigests.ToArray()

    $findings = New-Object System.Collections.Generic.List[object]
    $matchedBy = @{}
    for ($i = 0; $i -lt $opDigests.Count; $i++) {
        if ($i % 25 -eq 0) {
            Write-Progress -Activity 'Comparing items' -Status "$($i + 1) of $($opDigests.Count)" -PercentComplete ([int]($i * 100 / [math]::Max(1, $opDigests.Count)))
        }
        $pair = $match.Pairs[$i]
        if ($null -eq $pair) {
            $findings.Add((New-PasswordComparisonFinding -Finding 'MissingItem' -Detail 'no Bitwarden item with this title' -OpItem $opDigests[$i]))
            continue
        }
        $matchedBy[$pair.MatchedBy] = 1 + [int]$matchedBy[$pair.MatchedBy]
        foreach ($finding in @(Get-PasswordComparisonPairFinding -Pair $pair)) { $findings.Add($finding) }
    }
    Write-Progress -Activity 'Comparing items' -Completed

    $mappings = @($match.Pairs | Where-Object { $null -ne $_ } | Group-Object -Property { $_.OnePassword.Vault }, { $_.Bitwarden.Folder })
    foreach ($group in $mappings) {
        $first = $group.Group[0]
        $findings.Add([pscustomobject]@{
                PSTypeName      = 'DotfilesHelpers.PasswordComparisonFinding'
                Severity        = $script:PasswordComparisonSeverity['FolderMapping']
                Finding         = 'FolderMapping'
                Title           = "($($group.Count) item(s))"
                Vault           = $first.OnePassword.Vault
                State           = ''
                Category        = ''
                BitwardenType   = ''
                BitwardenFolder = $first.Bitwarden.Folder
                Detail          = "$($group.Count) item(s) from vault '$($first.OnePassword.Vault)' are in Bitwarden folder '$($first.Bitwarden.Folder)'"
                MatchedBy       = ''
                OnePasswordId   = ''
                BitwardenId     = ''
            })
    }

    foreach ($bw in $match.UnmatchedBitwarden) {
        $findings.Add((New-PasswordComparisonFinding -Finding 'UnmatchedBitwardenItem' -Detail 'no 1Password item with this title' -Bitwarden $bw))
    }

    $findingOrder = @($script:PasswordComparisonSeverity.Keys)
    $severityOrder = @{ Error = 0; Warning = 1; Info = 2 }
    $sorted = @($findings | Sort-Object -Property @{ Expression = { $severityOrder[$_.Severity] } }, @{ Expression = { [array]::IndexOf($findingOrder, $_.Finding) } }, Vault, Title)

    if (-not $NoSummary) {
        $archivedOp = @($opDigests | Where-Object { $_.State -eq 'ARCHIVED' }).Count
        $archivedBw = @($bwDigests | Where-Object { $_.Archived }).Count
        $passkeysBw = @($bwDigests | Where-Object { $_.PasskeyCount -gt 0 }).Count
        $missingCount = @($sorted | Where-Object { $_.Finding -eq 'MissingItem' }).Count
        Write-Host ''
        Write-Host ("Bitwarden server: {0}" -f $bitwarden.ServerUrl)
        Write-Host ("1Password: {0} item(s), {1} archived. Bitwarden: {2} item(s), {3} archived, {4} with a passkey." -f $opDigests.Count, $archivedOp, $bwDigests.Count, $archivedBw, $passkeysBw)
        Write-Host ("Matched {0}: {1} on title+username+host, {2} on title only. Missing in Bitwarden: {3}. Bitwarden-only: {4}." -f ($opDigests.Count - $missingCount), [int]$matchedBy['title+username+host'], [int]$matchedBy['title'], $missingCount, $match.UnmatchedBitwarden.Count)
        $summary = $sorted |
            Group-Object -Property Severity, Finding |
            ForEach-Object {
                $first = $_.Group[0]
                [pscustomobject]@{
                    Severity = $first.Severity
                    Finding  = $first.Finding
                    Rows     = $_.Count
                }
            }
        if ($summary) { Write-Host (($summary | Format-Table -AutoSize | Out-String).TrimEnd()) }
        Write-Host ''
    }

    return $sorted
}
