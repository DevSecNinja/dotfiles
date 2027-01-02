# Pre-migration checker: 1Password -> Bitwarden / Apple Passwords
#
# Reads every item with the 1Password CLI (`op`) in memory, then flags the
# items that a migration target will reject or silently strip. Neither
# Credential Exchange nor Apple's CSV import explains what went wrong, so this
# runs beforehand and names each problem item, target and rule.
#
# Safety: values are only measured (UTF-8 byte length, URL scheme, field count)
# and never printed, logged or written to disk. Error messages never include
# op's stdout, which holds item JSON. Nothing in 1Password is changed.
#
# The rules live in $script:PasswordMigrationTargets below: one table per
# target, with sources. Update the limits there when a target changes.
#
# See docs/password-migration.md for the user guide and the research behind
# each rule.

# Severity meaning, shared by all targets:
#   Error    The import fails, or the item does not arrive at all.
#   Warning  The item arrives, but data on it is lost.
#   Info     Undocumented behaviour worth testing after the import.
$script:PasswordMigrationTargets = [ordered]@{
    # 1Password for iOS (Credential Exchange) -> Bitwarden, self-hosted.
    # The server rejects the whole import with an unlogged HTTP 400 when one
    # encrypted value is longer than its [EncryptedStringLength] attribute.
    # Source: bitwarden/server v2026.11.3, src/Api/Vault/Models/
    #   Request/CipherRequestModel.cs  Name 1000, Notes 10000
    #   CipherLoginModel.cs            Username 1000, Password 5000, Totp 1000, Uri 10000
    #   CipherFieldModel.cs            Name 1000, Value 5000
    #   CipherSSHKeyModel.cs           PrivateKey 5000, PublicKey 5000, KeyFingerprint 1000
    #   CipherCardModel.cs             every field 1000
    #   CipherIdentityModel.cs         every field 1000
    # See also https://github.com/bitwarden/ios/issues/3017
    #
    # What the client-side importer silently drops or skips comes from
    # bitwarden/sdk-internal crates/bitwarden-exporters/src/cxf/import.rs
    # (a5379a25): no "file" credential handling (attachments dropped; a
    # file-only item yields no cipher and is skipped), only the first TOTP is
    # kept, an SSH key it cannot convert (not Ed25519, RSA or ECDSA) is skipped,
    # and archive state is not mapped. The 1Password phone export includes
    # archived items (owner's migration test, 2027-01-01).
    Bitwarden         = @{
        Route           = '1Password for iOS Credential Exchange -> Bitwarden'
        # Maximum length of the *encrypted* string (EncString type 2), per field.
        EncryptedLimits = [ordered]@{
            Name           = 1000
            Notes          = 10000
            LoginUsername  = 1000
            LoginPassword  = 5000
            LoginTotp      = 1000
            LoginUri       = 10000
            FieldName      = 1000
            FieldValue     = 5000
            SshPrivateKey  = 5000
            SshPublicKey   = 5000
            SshFingerprint = 1000
            CardField      = 1000
            IdentityField  = 1000
        }
        # Values above this share of the plaintext maximum are flagged as near
        # the limit: the owner's import test found ~7,000 bytes of notes and
        # ~3,500 bytes of secrets safe (0.94 of 7,439 and 3,695).
        SafeRatio       = 0.94
        SshKeyTypes     = @('ssh-ed25519', 'ssh-rsa', 'ecdsa-sha2-nistp256', 'ecdsa-sha2-nistp384', 'ecdsa-sha2-nistp521')
        Rules           = [ordered]@{
            FieldTooLong      = 'Error'
            ItemSkipped       = 'Error'
            FieldNearLimit    = 'Warning'
            SshKeyDropped     = 'Warning'
            Attachments       = 'Warning'
            ExtraOtp          = 'Info'
            ArchivedAsActive  = 'Info'
        }
    }

    # 1Password for iOS/iPadOS 26+ (Settings > Advanced > Start Export) ->
    # Apple Passwords. Apple documents no per-type acceptance list or limits.
    # Sources:
    #   https://support.1password.com/export/ (iOS export via Credential Exchange)
    #   https://releases.1password.com/ios/stable/8.12.4/ (fixed export failure
    #     on empty or incomplete website addresses)
    #   https://developer.apple.com/documentation/authenticationservices/asimportablecredential
    #   https://support.apple.com/guide/passwords/welcome/mac (passwords,
    #     passkeys, verification codes, Wi-Fi; no cards, identities or files)
    ApplePasswords    = @{
        Route               = '1Password for iOS Credential Exchange -> Apple Passwords'
        SupportedCategories = @('LOGIN', 'PASSWORD')
        Rules               = [ordered]@{
            UnsupportedCategory = 'Warning'
            CustomFields        = 'Warning'
            Attachments         = 'Warning'
            ExtraWebsites       = 'Info'
            NoWebsite           = 'Info'
            NonWebWebsite       = 'Info'
            MultipleOtp         = 'Info'
        }
    }

    # 1Password 8 desktop CSV export -> Apple Passwords on Mac
    # (File > Import Passwords from File) or iCloud Passwords for Windows.
    # Sources:
    #   https://support.1password.com/export/ (CSV has Login and Password items
    #     only; no custom fields; passkeys only export from iOS/Android)
    #   https://support.apple.com/guide/passwords/mchl2f1a184c/mac (import does
    #     not replace existing passwords; failures can be reviewed)
    #   https://www.1password.community/1password-at-home-31/csv-file-export-from-1password-not-showing-all-websites-only-one-website-in-each-entry-21800
    #   https://github.com/0xCharlie7/apple-passwords-duplicate-import-fix
    #     (anecdotal: later rows sharing a website were skipped)
    ApplePasswordsCsv = @{
        Route               = '1Password desktop CSV -> Apple Passwords import'
        SupportedCategories = @('LOGIN', 'PASSWORD')
        Rules               = [ordered]@{
            UnsupportedCategory = 'Error'
            CustomFields        = 'Warning'
            Attachments         = 'Warning'
            ExtraWebsites       = 'Warning'
            Passkey             = 'Warning'
            MultipleOtp         = 'Warning'
            NoWebsite           = 'Warning'
            NonWebWebsite       = 'Info'
            OtpViaCsv           = 'Info'
            DuplicateWebsite    = 'Info'
        }
    }
}

# Short rule names used in the output and summary, per rule id.
$script:PasswordMigrationRuleNames = @{
    FieldTooLong        = 'Field too long'
    UnsupportedCategory = 'Item type not supported'
    CustomFields        = 'Custom fields dropped'
    Attachments         = 'File attachments dropped'
    ExtraWebsites       = 'Extra websites dropped'
    NoWebsite           = 'No website URL'
    NonWebWebsite       = 'Website is not http(s)'
    MultipleOtp         = 'Multiple one-time passwords'
    Passkey             = 'Passkey not transferred'
    OtpViaCsv           = 'One-time password via CSV'
    DuplicateWebsite    = 'Duplicate website'
    ItemSkipped         = 'Item skipped by importer'
    SshKeyDropped       = 'SSH key dropped'
    FieldNearLimit      = 'Field near limit'
    ExtraOtp            = 'Extra one-time passwords dropped'
    ArchivedAsActive    = 'Archived item imported as active'
}

# 1Password field ids that Bitwarden's Credential Exchange importer maps to
# built-in Card and Identity properties (1,000 each), per 1Password category.
# Other fields on these items become custom fields. Source:
# bitwarden/sdk-internal crates/bitwarden-exporters/src/cxf/{card,identity}.rs
# (passport, driver's license and identity-document numbers and names go to
# Identity properties). 1Password's own CXF field mapping is undocumented.
$script:PasswordMigrationCardFieldIds = @('cardholder', 'type', 'ccnum', 'cvv', 'expiry')
$script:PasswordMigrationIdentityFieldIds = @{
    IDENTITY               = @('firstname', 'initial', 'lastname', 'company', 'address', 'email', 'defphone', 'username')
    PASSPORT               = @('fullname', 'number', 'issuing_country')
    DRIVER_LICENSE         = @('fullname', 'number', 'state', 'country', 'address')
    SOCIAL_SECURITY_NUMBER = @('name', 'number')
}
# Full-name fields that Bitwarden splits into first and last name.
$script:PasswordMigrationSplitNameFieldIds = @{
    PASSPORT               = @('fullname')
    DRIVER_LICENSE         = @('fullname')
    SOCIAL_SECURITY_NUMBER = @('name')
}

function Invoke-PasswordMigrationNative {
    <#
    .SYNOPSIS
        Run a native executable with separate stdout and stderr, in memory.
    .DESCRIPTION
        Uses System.Diagnostics.Process so stdout (item JSON) and stderr (op's
        error text) stay apart without a temp file, UTF-8 is used in both
        directions on Windows PowerShell 5.1 as well, and a hung approval prompt
        is killed after -TimeoutSeconds instead of blocking forever.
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
    # Share the caller's console, like a normal `& op` call, so the 1Password
    # app integration sees the same terminal session.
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
    # One deadline covers writing stdin and waiting for exit, so a child that
    # never reads its input cannot block past -TimeoutSeconds.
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
                $writeTask = $stdin.WriteAsync($bytes, 0, $bytes.Length)
                if (-not $writeTask.Wait((& $remainingMs))) { return (& $timedOut) }
                if (-not $stdin.FlushAsync().Wait((& $remainingMs))) { return (& $timedOut) }
            }
            catch {
                # The child exited without reading all input (broken pipe);
                # its exit code and stderr below say why.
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

function Get-PasswordMigrationOpPath {
    <#
    .SYNOPSIS
        Return the path of the 1Password CLI, or throw with install guidance.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $command = Get-Command -Name op -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) {
        throw 'The 1Password CLI (op) was not found on PATH. Install it from https://developer.1password.com/docs/cli/get-started/ and enable Settings > Developer > Integrate with 1Password CLI.'
    }
    return $command.Source
}

function Invoke-PasswordMigrationOp {
    <#
    .SYNOPSIS
        Run one `op` command and return its stdout, or throw a clear error.
    .DESCRIPTION
        Checks the exit code of every call. The error names the operation and
        quotes op's stderr with a hint for the common failures (approval timed
        out or dismissed, not signed in, unknown vault). It never quotes stdout,
        which can hold item JSON.
    .PARAMETER Arguments
        Arguments for op.
    .PARAMETER InputText
        Text piped to op's stdin.
    .PARAMETER Operation
        Human-readable description used in the error message.
    .PARAMETER OpPath
        Path of the op executable.
    .PARAMETER TimeoutSeconds
        How long to wait for op, including the approval prompt.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InputText,

        [Parameter(Mandatory = $true)]
        [string]$Operation,

        [Parameter(Mandatory = $true)]
        [string]$OpPath,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSeconds = 600
    )

    $result = Invoke-PasswordMigrationNative -FilePath $OpPath -ArgumentList $Arguments -InputText $InputText -TimeoutSeconds $TimeoutSeconds

    if ($null -eq $result -or $null -eq $result.PSObject.Properties['ExitCode']) {
        throw "$Operation returned no result from op."
    }
    if ($result.TimedOut) {
        throw "$Operation did not finish within $TimeoutSeconds seconds. If 1Password asked for approval, approve it and run again; for a very large account raise -TimeoutSeconds."
    }

    # $LASTEXITCODE is not set by System.Diagnostics.Process; check the code we captured.
    if ($result.ExitCode -ne 0) {
        $stderr = ([string]$result.StdErr).Trim()
        if ($stderr.Length -gt 500) { $stderr = $stderr.Substring(0, 500) + '...' }
        $hint = switch -Regex ($stderr) {
            '(?i)authori[sz]ation.*(timeout|timed out)|(?i)timed out waiting' { ' 1Password approval timed out: unlock 1Password, approve the prompt, then run again.'; break }
            '(?i)(dismissed|denied|declined|cancel)' { ' The 1Password approval prompt was dismissed; run again and approve it.'; break }
            '(?i)(not signed in|no accounts? (configured|found)|sign ?in)' { ' Unlock the 1Password app with Settings > Developer > Integrate with 1Password CLI enabled, or run ''op signin''.'; break }
            '(?i)isn''t a vault|vault .*not found' { ' Check the vault name with ''op vault list''.'; break }
            default { '' }
        }
        if ([string]::IsNullOrEmpty($stderr)) { $stderr = '(no error output)' }
        throw "$Operation failed (op exit code $($result.ExitCode)): $stderr$hint"
    }

    return [string]$result.StdOut
}

function Split-PasswordMigrationJsonStream {
    <#
    .SYNOPSIS
        Split op's output into individual JSON documents.
    .DESCRIPTION
        `op item get -` prints one JSON object per item back to back, which
        ConvertFrom-Json cannot parse in one go. This scans for top-level
        objects, skipping braces inside strings. A JSON array is returned
        as-is so a future op that prints an array still works.
    .PARAMETER Text
        Raw stdout from op.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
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
                if ($depth -lt 0) { throw 'op returned malformed JSON (unbalanced braces).' }
                if ($depth -eq 0) { $documents.Add($trimmed.Substring($start, $i - $start + 1)) }
            }
            default {
                if ($depth -eq 0 -and -not [char]::IsWhiteSpace($c)) {
                    throw 'op returned unexpected text between JSON objects.'
                }
            }
        }
    }
    if ($depth -ne 0 -or $inString) { throw 'op returned truncated JSON.' }
    return $documents.ToArray()
}

function ConvertFrom-PasswordMigrationJson {
    <#
    .SYNOPSIS
        Parse op's JSON output into objects without echoing it on failure.
    .PARAMETER Text
        Raw stdout from op.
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
    foreach ($document in (Split-PasswordMigrationJsonStream -Text $Text)) {
        try {
            $parsed = ConvertFrom-Json -InputObject $document -ErrorAction Stop
        }
        catch {
            # The document can hold secrets: report the position only.
            throw "$Operation returned output that is not valid JSON."
        }
        foreach ($entry in @($parsed | Where-Object { $null -ne $_ })) { $objects.Add($entry) }
    }
    return $objects.ToArray()
}

function Get-PasswordMigrationUtf8Length {
    <#
    .SYNOPSIS
        UTF-8 byte length of a field value; 0 for null or empty.
    .PARAMETER Value
        A string, or an object (e.g. an address) that is measured as compact JSON.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value) { return 0 }
    if ($Value -isnot [string]) {
        if ($Value -is [ValueType]) { $Value = [string]$Value }
        else { $Value = ConvertTo-Json -InputObject $Value -Compress -Depth 5 }
    }
    return [System.Text.Encoding]::UTF8.GetByteCount([string]$Value)
}

function ConvertTo-BitwardenTotpShape {
    <#
    .SYNOPSIS
        A placeholder with the length of the TOTP string Bitwarden will store.
    .DESCRIPTION
        Bitwarden's Credential Exchange importer rebuilds the one-time password
        as its own URI before encrypting it (bitwarden/sdk-internal
        crates/bitwarden-vault/src/totp.rs, Display for Totp):
        otpauth://totp/<issuer>:<account>?secret=<BASE32>[&issuer=..][&period=..][&algorithm=..][&digits=..]
        with issuer and account percent-encoded (every non-alphanumeric byte
        becomes %XX, colons removed) and the secret re-encoded as unpadded
        Base32; steam:// secrets stay steam://<BASE32>. This parses 1Password's
        value the way Bitwarden parses a key and returns a string of the same
        length, with the secret replaced by 'A's, so the secret is not copied.
    .PARAMETER Value
        The OTP field value from op: an otpauth:// URI, a steam:// URI or a raw
        Base32 secret.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    $key = $Value.Trim().ToLowerInvariant()
    if ($key -eq '') { return '' }

    $base32Length = {
        param([string]$Secret)
        $chars = ($Secret.ToUpperInvariant() -replace '[^A-Z2-7]', '').Length
        $bytes = [math]::Floor($chars * 5 / 8)
        [int][math]::Ceiling($bytes * 8 / 5)
    }
    $encodedLength = {
        param([string]$Text)
        $length = 0
        foreach ($byte in [System.Text.Encoding]::UTF8.GetBytes($Text)) {
            $isAlnum = ($byte -ge 48 -and $byte -le 57) -or ($byte -ge 65 -and $byte -le 90) -or ($byte -ge 97 -and $byte -le 122)
            $length += if ($isAlnum) { 1 } else { 3 }
        }
        $length
    }

    if ($key.StartsWith('steam://')) { return 'steam://' + ('A' * (& $base32Length $key.Substring(8))) }

    $issuer = $null
    $account = $null
    $query = @{}
    $secret = $key
    if ($key.StartsWith('otpauth://')) {
        $rest = $key.Substring(10)
        # Bitwarden reads only the path and query; a #fragment is ignored.
        $hash = $rest.IndexOf('#')
        if ($hash -ge 0) { $rest = $rest.Substring(0, $hash) }
        $queryText = ''
        $questionMark = $rest.IndexOf('?')
        if ($questionMark -ge 0) { $queryText = $rest.Substring($questionMark + 1); $rest = $rest.Substring(0, $questionMark) }
        $slash = $rest.IndexOf('/')
        if ($slash -ge 0) {
            $label = [uri]::UnescapeDataString($rest.Substring($slash + 1))
            $colon = $label.IndexOf(':')
            if ($colon -ge 0) { $issuer = $label.Substring(0, $colon).Trim(); $account = $label.Substring($colon + 1).Trim() }
            else { $account = $label }
        }
        foreach ($pair in ($queryText -split '&')) {
            if ($pair -eq '') { continue }
            $parts = $pair -split '=', 2
            $name = [uri]::UnescapeDataString($parts[0].Replace('+', ' '))
            $val = if ($parts.Count -gt 1) { [uri]::UnescapeDataString($parts[1].Replace('+', ' ')) } else { '' }
            # Bitwarden collects the pairs into a HashMap: the last duplicate wins.
            $query[$name] = $val
        }
        if ($query.ContainsKey('issuer')) { $issuer = $query['issuer'] }
        $secret = if ($query.ContainsKey('secret')) { $query['secret'] } else { '' }
    }

    $label = ''
    if ($null -ne $account) {
        $accountPart = 'x' * (& $encodedLength $account.Replace(':', ''))
        $label = if ($null -ne $issuer) { ('x' * (& $encodedLength $issuer.Replace(':', ''))) + ':' + $accountPart } else { $accountPart }
    }
    # url.set_path("") leaves no slash: otpauth://totp?secret=...
    $path = if ($label -ne '') { '/' + $label } else { '' }
    $shape = 'otpauth://totp' + $path + '?secret=' + ('A' * (& $base32Length $secret))
    if ($null -ne $issuer) { $shape += '&issuer=' + ('x' * (& $encodedLength $issuer.Replace(':', ''))) }

    $period = 0
    if ($query.ContainsKey('period') -and [int]::TryParse($query['period'], [ref]$period) -and [math]::Max(1, $period) -ne 30) { $shape += '&period=' + [math]::Max(1, $period) }
    if ($query.ContainsKey('algorithm') -and $query['algorithm'] -in @('sha256', 'sha512')) { $shape += '&algorithm=' + $query['algorithm'] }
    $digits = 0
    if ($query.ContainsKey('digits') -and [int]::TryParse($query['digits'], [ref]$digits) -and [math]::Min(10, [math]::Max(0, $digits)) -ne 6) { $shape += '&digits=' + [math]::Min(10, [math]::Max(0, $digits)) }
    return $shape
}

function Test-PasswordMigrationBlob {
    <#
    .SYNOPSIS
        True when a value looks like a base64 or PEM blob (a PFX, a certificate).
    .PARAMETER Value
        Field value; only its shape is inspected.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($Value -match '-----BEGIN [A-Z0-9 ]+-----') { return $true }
    $compact = $Value -replace '\s', ''
    # Real base64 of this size always mixes upper case, lower case and digits.
    return ($compact.Length -ge 256 -and $compact -cmatch '^[A-Za-z0-9+/_\-]+={0,2}$' -and
        $compact -cmatch '[A-Z]' -and $compact -cmatch '[a-z]' -and $compact -match '[0-9]')
}

function Get-BitwardenMaxPlaintextLength {
    <#
    .SYNOPSIS
        Largest UTF-8 plaintext that still fits a Bitwarden encrypted-length limit.
    .DESCRIPTION
        Bitwarden stores each value as an EncString type 2:
        "2." + base64(IV, 16 bytes) + "|" + base64(AES-CBC ciphertext) + "|" + base64(HMAC, 32 bytes).
        The fixed parts take 2 + 24 + 1 + 1 + 44 = 72 characters. PKCS#7 padding
        rounds the ciphertext up to the next 16-byte block (a full block when the
        plaintext is already aligned), and base64 turns every 3 bytes into 4
        characters. For limits 1000, 5000 and 10000 this gives 687, 3695 and
        7439 bytes.
    .PARAMETER EncryptedLimit
        The [EncryptedStringLength] value from the Bitwarden server model.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateRange(73, [int]::MaxValue)]
        [int]$EncryptedLimit
    )

    $maxBase64Chars = $EncryptedLimit - 72
    $maxCipherBytes = [math]::Floor($maxBase64Chars / 4) * 3
    $maxBlocks = [math]::Floor($maxCipherBytes / 16)
    if ($maxBlocks -lt 1) { return 0 }
    return [int]($maxBlocks * 16 - 1)
}

function Format-PasswordMigrationCategory {
    <#
    .SYNOPSIS
        Turn an op category id (SECURE_NOTE) into a display name (Secure Note).
    .PARAMETER Category
        Category id from op.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Category
    )

    if ([string]::IsNullOrWhiteSpace($Category)) { return 'Unknown' }
    $special = @{ API_CREDENTIAL = 'API Credential'; SSH_KEY = 'SSH Key'; CUSTOM = 'Custom' }
    if ($special.ContainsKey($Category)) { return $special[$Category] }
    $words = $Category.ToLowerInvariant() -split '_' | Where-Object { $_ } | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) }
    return ($words -join ' ')
}

function Get-PasswordMigrationFinding {
    <#
    .SYNOPSIS
        Evaluate the rules of one target against one 1Password item.
    .DESCRIPTION
        Pure function over one item object as printed by `op item get
        --format json`. Emits one finding per problem. Findings describe
        lengths, counts, field labels, URL schemes and hosts, never values.
        Cross-item rules (duplicate websites) are evaluated by the caller.
    .PARAMETER Item
        Item object from op.
    .PARAMETER Target
        Key of $script:PasswordMigrationTargets.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Item,

        [Parameter(Mandatory = $true)]
        [string]$Target
    )

    $definition = $script:PasswordMigrationTargets[$Target]
    if ($null -eq $definition) { throw "Unknown migration target '$Target'." }
    $rules = $definition.Rules

    $category = [string]$Item.category
    $categoryName = Format-PasswordMigrationCategory -Category $category
    $vaultName = if ($Item.vault) { [string]$Item.vault.name } else { '' }
    $fields = @($Item.fields | Where-Object { $null -ne $_ })
    # Keep empty website entries: they are findings in their own right.
    $urls = @($Item.urls | Where-Object { $null -ne $_ })
    $websites = @($urls | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.href) })
    $files = @($Item.files | Where-Object { $null -ne $_ })
    $isLoginLike = $category -in @('LOGIN', 'PASSWORD')
    $state = if ([string]::IsNullOrWhiteSpace([string]$Item.state)) { 'ACTIVE' } else { ([string]$Item.state).ToUpperInvariant() }

    $newFinding = {
        param([string]$RuleId, [string]$Detail)
        [pscustomobject]@{
            PSTypeName = 'DotfilesHelpers.PasswordMigrationFinding'
            Target     = $Target
            Severity   = $rules[$RuleId]
            Title      = [string]$Item.title
            Vault      = $vaultName
            Category   = $categoryName
            State      = $state
            Rule       = $script:PasswordMigrationRuleNames[$RuleId]
            Detail     = $Detail
            ItemId     = [string]$Item.id
        }
    }

    $notesFields = @($fields | Where-Object { $_.purpose -eq 'NOTES' })
    $otpFields = @($fields | Where-Object { $_.type -eq 'OTP' })
    # Current op versions do not print passkeys; this catches them if one ever does.
    $passkeyFields = @($fields | Where-Object { [string]$_.type -match '(?i)passkey' -or [string]$_.id -match '(?i)^passkey' })
    $customFields = @($fields | Where-Object {
            $_.purpose -notin @('USERNAME', 'PASSWORD', 'NOTES') -and $_.type -ne 'OTP' -and $_ -notin $passkeyFields
        })

    if ($rules.Contains('FieldTooLong')) {
        $limits = $definition.EncryptedLimits
        $checkLength = {
            param([string]$What, [object]$Value, [string]$LimitKey)
            $bytes = Get-PasswordMigrationUtf8Length -Value $Value
            if ($bytes -eq 0) { return }
            $max = Get-BitwardenMaxPlaintextLength -EncryptedLimit $limits[$LimitKey]
            $safe = [int][math]::Floor($max * $definition.SafeRatio)
            # Free-text values holding a base64 or PEM blob (a PFX, a
            # certificate) are the usual oversized case; a file fits better.
            $hint = ''
            if ($LimitKey -in @('FieldValue', 'LoginPassword', 'Notes') -and (Test-PasswordMigrationBlob -Value ([string]$Value))) {
                $hint = '; looks like base64/PEM data (a PFX or certificate?): move it to a file attachment'
            }
            # Invariant culture: the same text (8,912) on every machine.
            $culture = [System.Globalization.CultureInfo]::InvariantCulture
            if ($bytes -gt $max) {
                & $newFinding 'FieldTooLong' ([string]::Format($culture, '{0} {1:N0} bytes > {2:N0} (limit {3:N0} encrypted chars){4}', $What, $bytes, $max, $limits[$LimitKey], $hint))
            }
            elseif ($rules.Contains('FieldNearLimit') -and $bytes -gt $safe) {
                & $newFinding 'FieldNearLimit' ([string]::Format($culture, '{0} {1:N0} bytes, near the {2:N0} limit (safe up to {3:N0}){4}', $What, $bytes, $max, $safe, $hint))
            }
        }

        & $checkLength 'name' $Item.title 'Name'
        foreach ($field in $notesFields) { & $checkLength 'notes' $field.value 'Notes' }

        $index = 0
        foreach ($url in $urls) {
            $index++
            & $checkLength "website #$index" $url.href 'LoginUri'
        }

        $firstOtp = $true
        foreach ($field in $fields) {
            if ($field.purpose -eq 'NOTES' -or $field -in $passkeyFields) { continue }
            $label = [string]$field.label
            $id = [string]$field.id
            $limitKey = 'FieldValue'
            $what = "field '$label' value"

            $value = $field.value
            if ($field.purpose -eq 'USERNAME') { $limitKey = 'LoginUsername'; $what = 'username' }
            elseif ($field.purpose -eq 'PASSWORD') { $limitKey = 'LoginPassword'; $what = 'password' }
            elseif ($field.type -eq 'OTP' -and $firstOtp) {
                # Bitwarden turns the first TOTP of any item into a Login TOTP
                # and stores its own otpauth URI, not 1Password's value.
                $limitKey = 'LoginTotp'; $what = 'one-time password (as otpauth URI)'; $firstOtp = $false
                $value = ConvertTo-BitwardenTotpShape -Value ([string]$field.value)
            }
            elseif ($category -eq 'SSH_KEY' -and $id -eq 'private_key') { $limitKey = 'SshPrivateKey'; $what = 'SSH private key' }
            elseif ($category -eq 'SSH_KEY' -and $id -eq 'public_key') { $limitKey = 'SshPublicKey'; $what = 'SSH public key' }
            elseif ($category -eq 'SSH_KEY' -and $id -eq 'fingerprint') { $limitKey = 'SshFingerprint'; $what = 'SSH key fingerprint' }
            elseif ($category -eq 'CREDIT_CARD' -and $id -in $script:PasswordMigrationCardFieldIds) { $limitKey = 'CardField'; $what = "card field '$label'" }
            elseif ($script:PasswordMigrationIdentityFieldIds.ContainsKey($category) -and $id -in $script:PasswordMigrationIdentityFieldIds[$category]) {
                $limitKey = 'IdentityField'; $what = "identity field '$label'"
                if ($id -in $script:PasswordMigrationSplitNameFieldIds[$category]) {
                    # Bitwarden splits a full name into first name and the rest
                    # (split_whitespace); each part has its own limit.
                    $parts = @(([string]$field.value).Trim() -split '\s+' | Where-Object { $_ })
                    if ($parts.Count -gt 1) {
                        $first = $parts[0]
                        $last = $parts[1..($parts.Count - 1)] -join ' '
                        $value = if ((Get-PasswordMigrationUtf8Length -Value $first) -ge (Get-PasswordMigrationUtf8Length -Value $last)) { $first } else { $last }
                        $what = "identity field '$label' (longest name part)"
                    }
                }
            }
            else {
                # Anything else becomes a Bitwarden custom field: label and value.
                & $checkLength "field name '$($label.Substring(0, [math]::Min(40, $label.Length)))'" $label 'FieldName'
            }
            & $checkLength $what $value $limitKey
        }
    }

    if ($rules.Contains('ItemSkipped')) {
        # Content the Credential Exchange importer can turn into a cipher.
        $hasContent = $websites.Count -gt 0 -or @($fields | Where-Object { (Get-PasswordMigrationUtf8Length -Value $_.value) -gt 0 }).Count -gt 0
        if (-not $hasContent) {
            $detail = if ($files.Count -gt 0) {
                'only file attachments: the importer ignores files, so the item is skipped'
            }
            else {
                'no content besides the title: the importer creates no item'
            }
            & $newFinding 'ItemSkipped' $detail
        }
        elseif ($rules.Contains('Attachments') -and $files.Count -gt 0) {
            & $newFinding 'Attachments' ("{0} file attachment(s) dropped: the importer ignores files" -f $files.Count)
        }

        if ($category -eq 'SSH_KEY') {
            $publicKey = @($fields | Where-Object { $_.id -eq 'public_key' } | Select-Object -First 1)
            $keyType = if ($publicKey.Count -gt 0) { (([string]$publicKey[0].value).Trim() -split '\s+')[0] } else { '' }
            if ($keyType -ne '' -and $keyType -notin $definition.SshKeyTypes) {
                # Notes and other fields still become a Secure Note; only a
                # key-only item disappears completely.
                $sshFieldIds = @('private_key', 'public_key', 'fingerprint', 'key_type')
                $survivors = @($fields | Where-Object { $_.id -notin $sshFieldIds -and (Get-PasswordMigrationUtf8Length -Value $_.value) -gt 0 })
                if ($survivors.Count -gt 0) {
                    & $newFinding 'SshKeyDropped' "SSH key type '$keyType' can't be converted (Ed25519, RSA or ECDSA only): the key is dropped, the other fields arrive as a Secure Note"
                }
                else {
                    & $newFinding 'ItemSkipped' "SSH key type '$keyType' can't be converted (Ed25519, RSA or ECDSA only): the importer skips the item"
                }
            }
        }

        if ($rules.Contains('ExtraOtp') -and $otpFields.Count -gt 1) {
            & $newFinding 'ExtraOtp' ("{0} one-time passwords; the importer keeps only the first code" -f $otpFields.Count)
        }
        if ($rules.Contains('ArchivedAsActive') -and $state -eq 'ARCHIVED') {
            & $newFinding 'ArchivedAsActive' 'archived in 1Password; Credential Exchange includes it and Bitwarden imports it as an active item'
        }
    }

    if ($rules.Contains('UnsupportedCategory') -and -not ($category -in $definition.SupportedCategories)) {
        $detail = if ($Target -eq 'ApplePasswordsCsv') {
            "item type not exported to CSV: $categoryName (1Password CSV has Login and Password items only)"
        }
        else {
            "item type not supported: $categoryName (Apple Passwords has no equivalent; transfer is undocumented)"
        }
        & $newFinding 'UnsupportedCategory' $detail
    }

    # The remaining rules describe what happens to a Login or Password item;
    # other categories are already reported above.
    if (-not $isLoginLike) { return }

    if ($rules.Contains('CustomFields') -and $customFields.Count -gt 0) {
        $labels = @($customFields | Select-Object -First 5 | ForEach-Object { "'" + [string]$_.label + "'" }) -join ', '
        if ($customFields.Count -gt 5) { $labels += ', ...' }
        & $newFinding 'CustomFields' ("{0} custom field(s) dropped: {1}" -f $customFields.Count, $labels)
    }

    # Bitwarden reports attachments in its own block above, for every item type.
    if ($rules.Contains('Attachments') -and -not $rules.Contains('ItemSkipped') -and $files.Count -gt 0) {
        & $newFinding 'Attachments' ("{0} file attachment(s) dropped" -f $files.Count)
    }

    if ($rules.Contains('Passkey') -and $passkeyFields.Count -gt 0) {
        & $newFinding 'Passkey' 'passkey won''t transfer via CSV; use the iOS Credential Exchange or re-register it'
    }

    if ($rules.Contains('ExtraWebsites') -and $websites.Count -gt 1) {
        $detail = if ($Target -eq 'ApplePasswordsCsv') {
            "{0} websites; CSV keeps only the primary one" -f $websites.Count
        }
        else {
            "{0} websites; transfer of the additional ones is undocumented" -f $websites.Count
        }
        & $newFinding 'ExtraWebsites' $detail
    }

    # The primary website decides: CSV exports only that one, and a valid
    # secondary URL must not hide an empty primary.
    $primaryUrl = Get-PasswordMigrationPrimaryUrl -Item $Item
    if ($rules.Contains('NoWebsite') -and [string]::IsNullOrWhiteSpace($primaryUrl)) {
        $what = if ($null -eq $primaryUrl) { 'no website URL' } else { 'primary website is empty' }
        $detail = if ($Target -eq 'ApplePasswordsCsv') {
            "$what; Apple's CSV import of rows without a website is undocumented"
        }
        else {
            "$what; 1Password for iOS before 8.12.4 failed the export on these"
        }
        & $newFinding 'NoWebsite' $detail
    }

    if ($rules.Contains('NonWebWebsite')) {
        foreach ($url in $urls) {
            $href = ([string]$url.href).Trim()
            if ($href -match '^(?i)https?://[^/\s]') { continue }
            # An empty primary is already reported as NoWebsite.
            if ($href -eq '' -and $url.primary -eq $true) { continue }
            $problem = if ($href -eq '') { 'empty website entry' }
            elseif ($href -match '^([A-Za-z][A-Za-z0-9+.\-]*):') { "website with '$($Matches[1])' scheme" }
            else { 'website with no scheme' }
            & $newFinding 'NonWebWebsite' "$problem; test it after the import"
        }
    }

    if ($rules.Contains('MultipleOtp') -and $otpFields.Count -gt 1) {
        $detail = if ($Target -eq 'ApplePasswordsCsv') {
            "{0} one-time passwords; CSV carries only one" -f $otpFields.Count
        }
        else {
            "{0} one-time passwords; Apple Passwords keeps one verification code per entry" -f $otpFields.Count
        }
        & $newFinding 'MultipleOtp' $detail
    }

    if ($rules.Contains('OtpViaCsv') -and $otpFields.Count -gt 0) {
        & $newFinding 'OtpViaCsv' 'one-time password import via CSV is undocumented; check the code after the import'
    }
}

function Get-PasswordMigrationPrimaryUrl {
    <#
    .SYNOPSIS
        The trimmed href of an item's primary website.
    .DESCRIPTION
        Returns $null when the item has no website entries, and an empty
        string when the primary (or, without a primary flag, the first) entry
        is empty. Empty entries are kept on purpose so a valid secondary URL
        cannot stand in for an empty primary.
    .PARAMETER Item
        Item object from op.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Item
    )

    $urls = @($Item.urls | Where-Object { $null -ne $_ })
    if ($urls.Count -eq 0) { return $null }
    $primary = @($urls | Where-Object { $_.primary -eq $true } | Select-Object -First 1)
    $entry = if ($primary.Count -gt 0) { $primary[0] } else { $urls[0] }
    return ([string]$entry.href).Trim()
}

function Get-PasswordMigrationWebsiteHost {
    <#
    .SYNOPSIS
        Lower-case host of an item's primary website, without "www.".
    .PARAMETER Item
        Item object from op.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Item
    )

    $href = Get-PasswordMigrationPrimaryUrl -Item $Item
    if ([string]::IsNullOrWhiteSpace($href)) { return $null }
    if ($href -notmatch '^[A-Za-z][A-Za-z0-9+.\-]*://') { $href = "https://$href" }
    $uri = $null
    if (-not [uri]::TryCreate($href, [UriKind]::Absolute, [ref]$uri) -or [string]::IsNullOrEmpty($uri.Host)) { return $null }
    return ($uri.Host.ToLowerInvariant() -replace '^www\.', '')
}

function Get-PasswordMigrationVaultItem {
    <#
    .SYNOPSIS
        Read the full items of the selected vaults through op, in memory.
    .DESCRIPTION
        One `op vault list`, then per vault one `op item list` piped into one
        `op item get -`. The first call triggers the 1Password approval; the
        rest reuse it. Every call's exit code and output shape is checked.
    .PARAMETER OpPath
        Path of the op executable.
    .PARAMETER Vault
        Vault names or ids; all vaults when omitted.
    .PARAMETER IncludeArchive
        Include archived items.
    .PARAMETER TimeoutSeconds
        Per op call.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpPath,

        [Parameter(Mandatory = $false)]
        [string[]]$Vault,

        [Parameter(Mandatory = $false)]
        [switch]$IncludeArchive,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSeconds = 600
    )

    $version = (Invoke-PasswordMigrationOp -OpPath $OpPath -Arguments @('--version') -Operation 'op --version' -TimeoutSeconds 60).Trim()
    if ($version -notmatch '^(\d+)\.(\d+)') {
        throw "Could not read the op version (got '$($version.Substring(0, [math]::Min(40, $version.Length)))')."
    }
    if ([int]$Matches[1] -lt 2) {
        throw "op $version is too old; install 1Password CLI 2.x from https://developer.1password.com/docs/cli/get-started/."
    }

    $vaultJson = Invoke-PasswordMigrationOp -OpPath $OpPath -Arguments @('vault', 'list', '--format', 'json') -Operation 'Listing vaults (op vault list)' -TimeoutSeconds $TimeoutSeconds
    $allVaults = @(ConvertFrom-PasswordMigrationJson -Text $vaultJson -Operation 'op vault list')
    foreach ($entry in $allVaults) {
        if ([string]::IsNullOrWhiteSpace([string]$entry.id) -or [string]::IsNullOrWhiteSpace([string]$entry.name)) {
            throw 'op vault list returned a vault without an id or name.'
        }
    }
    if ($allVaults.Count -eq 0) { throw 'op vault list returned no vaults. Check that the right account is signed in.' }

    $selected = if ($Vault) {
        foreach ($name in $Vault) {
            $match = @($allVaults | Where-Object { $_.name -eq $name -or $_.id -eq $name })
            if ($match.Count -eq 0) {
                throw "Vault '$name' was not found. Available vaults: $((@($allVaults | ForEach-Object { $_.name }) | Sort-Object) -join ', ')."
            }
            if ($match.Count -gt 1) {
                throw "Vault name '$name' matches $($match.Count) vaults; pass the vault id instead: $((@($match | ForEach-Object { $_.id })) -join ', ')."
            }
            $match[0]
        }
    }
    else { $allVaults }
    $selected = @($selected | Sort-Object -Property id -Unique | Sort-Object -Property name)

    $archiveArgs = if ($IncludeArchive) { @('--include-archive') } else { @() }
    $items = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($entry in $selected) {
        $index++
        Write-Progress -Activity 'Reading 1Password' -Status "Vault '$($entry.name)' ($index of $($selected.Count))" -PercentComplete ([int](($index - 1) * 100 / $selected.Count))

        $listArgs = @('item', 'list', '--vault', [string]$entry.id, '--format', 'json') + $archiveArgs
        $listJson = Invoke-PasswordMigrationOp -OpPath $OpPath -Arguments $listArgs -Operation "Listing items in vault '$($entry.name)' (op item list)" -TimeoutSeconds $TimeoutSeconds
        $summaries = @(ConvertFrom-PasswordMigrationJson -Text $listJson -Operation "op item list for vault '$($entry.name)'")
        if ($summaries.Count -eq 0) { continue }
        $expectedIds = @($summaries | ForEach-Object { [string]$_.id })
        if (@($expectedIds | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
            throw "op item list for vault '$($entry.name)' returned an item without an id."
        }

        # Batch: the item list (ids, titles and websites only) goes in on stdin.
        $getArgs = @('item', 'get', '-', '--format', 'json') + $archiveArgs
        $itemsJson = Invoke-PasswordMigrationOp -OpPath $OpPath -Arguments $getArgs -InputText $listJson -Operation "Reading $($summaries.Count) item(s) in vault '$($entry.name)' (op item get -)" -TimeoutSeconds $TimeoutSeconds
        $fullItems = @(ConvertFrom-PasswordMigrationJson -Text $itemsJson -Operation "op item get for vault '$($entry.name)'")

        $returnedIds = @($fullItems | ForEach-Object { [string]$_.id })
        $missing = @($expectedIds | Where-Object { $_ -notin $returnedIds })
        if ($missing.Count -gt 0) {
            throw "op item get returned $($fullItems.Count) of $($summaries.Count) item(s) for vault '$($entry.name)'; $($missing.Count) missing. Update the 1Password CLI and run again."
        }
        foreach ($item in $fullItems) {
            if ([string]::IsNullOrWhiteSpace([string]$item.category)) {
                throw "op item get returned item '$($item.id)' without a category."
            }
            $items.Add($item)
        }
    }
    Write-Progress -Activity 'Reading 1Password' -Completed
    return $items.ToArray()
}

function Test-PasswordMigration {
    <#
    .SYNOPSIS
        Flag 1Password items that a migration to Bitwarden or Apple Passwords
        will reject or strip, before you migrate.
    .DESCRIPTION
        Reads the selected vaults with the 1Password CLI, in memory only, and
        checks every item against the rules of each target. Outputs one object
        per problem (Target, Severity, Title, Vault, Category, State, Rule,
        Detail, ItemId) and prints a count per target and rule. Archived items
        are checked too, because Credential Exchange exports them. Secret values are only
        measured, never printed or written anywhere, and nothing in 1Password
        is changed.

        Targets:
          Bitwarden          1Password for iOS Credential Exchange -> Bitwarden.
                             Flags values over (or near) the server's encrypted
                             length limits, which fail the whole import with
                             HTTP 400, and items or data the importer skips.
          ApplePasswords     1Password for iOS/iPadOS 26+ Credential Exchange
                             -> Apple Passwords.
          ApplePasswordsCsv  1Password desktop CSV export -> Apple Passwords
                             import (Mac or iCloud for Windows).

        Severity: Error = import fails or the item is not transferred;
        Warning = data on the item is lost; Info = undocumented, test it.

        The op CLI does not show passkeys or password history, so those are not
        checked. See docs/password-migration.md.
    .PARAMETER Target
        One or more of Bitwarden, ApplePasswords, ApplePasswordsCsv.
    .PARAMETER Vault
        Vault names or ids to check. Defaults to every vault the account sees.
    .PARAMETER ExcludeArchive
        Skip archived items. By default they are checked, because the
        1Password Credential Exchange export includes them.
    .PARAMETER TimeoutSeconds
        Per op call, including the time to approve the 1Password prompt.
    .PARAMETER NoSummary
        Do not print the per-rule summary.
    .EXAMPLE
        Test-PasswordMigration -Target Bitwarden, ApplePasswords | Format-Table Target, Severity, Title, Vault, Rule, Detail
    .EXAMPLE
        Test-PasswordMigration -Target ApplePasswordsCsv -Vault Private | Where-Object Severity -eq 'Error'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The summary is for the person running the check; findings go to the pipeline.')]
    param(
        [Parameter(Mandatory = $false)]
        [ValidateSet('Bitwarden', 'ApplePasswords', 'ApplePasswordsCsv')]
        [string[]]$Target = @('Bitwarden', 'ApplePasswords'),

        [Parameter(Mandatory = $false)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Vault,

        [Parameter(Mandatory = $false)]
        [switch]$ExcludeArchive,

        [Parameter(Mandatory = $false)]
        [ValidateRange(10, 86400)]
        [int]$TimeoutSeconds = 600,

        [Parameter(Mandatory = $false)]
        [switch]$NoSummary
    )

    $ErrorActionPreference = 'Stop'
    $Target = @($Target | Select-Object -Unique)

    $opPath = Get-PasswordMigrationOpPath
    $items = @(Get-PasswordMigrationVaultItem -OpPath $opPath -Vault $Vault -IncludeArchive:(-not $ExcludeArchive) -TimeoutSeconds $TimeoutSeconds)

    $findings = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($item in $items) {
        $index++
        if ($index % 50 -eq 1) {
            Write-Progress -Activity 'Checking items' -Status "$index of $($items.Count)" -PercentComplete ([int](($index - 1) * 100 / [math]::Max(1, $items.Count)))
        }
        foreach ($name in $Target) {
            foreach ($finding in @(Get-PasswordMigrationFinding -Item $item -Target $name)) { $findings.Add($finding) }
        }
    }
    Write-Progress -Activity 'Checking items' -Completed

    $csvRules = if ($Target -contains 'ApplePasswordsCsv') { $script:PasswordMigrationTargets['ApplePasswordsCsv'] } else { $null }
    if ($csvRules -and $csvRules.Rules.Contains('DuplicateWebsite')) {
        $groups = $items |
            Where-Object { $_.category -in $csvRules.SupportedCategories } |
            ForEach-Object { [pscustomobject]@{ Item = $_; Host = (Get-PasswordMigrationWebsiteHost -Item $_) } } |
            Where-Object { $_.Host } |
            Group-Object -Property Host |
            Where-Object { $_.Count -gt 1 }
        foreach ($group in $groups) {
            foreach ($member in $group.Group) {
                $findings.Add([pscustomobject]@{
                        PSTypeName = 'DotfilesHelpers.PasswordMigrationFinding'
                        Target     = 'ApplePasswordsCsv'
                        Severity   = $csvRules.Rules['DuplicateWebsite']
                        Title      = [string]$member.Item.title
                        Vault      = [string]$member.Item.vault.name
                        Category   = Format-PasswordMigrationCategory -Category ([string]$member.Item.category)
                        State      = if ([string]::IsNullOrWhiteSpace([string]$member.Item.state)) { 'ACTIVE' } else { ([string]$member.Item.state).ToUpperInvariant() }
                        Rule       = $script:PasswordMigrationRuleNames['DuplicateWebsite']
                        Detail     = "shares website '$($group.Name)' with $($group.Count - 1) other item(s); Apple may skip later rows"
                        ItemId     = [string]$member.Item.id
                    })
            }
        }
    }

    $severityOrder = @{ Error = 0; Warning = 1; Info = 2 }
    $sorted = @($findings | Sort-Object -Property @{ Expression = { [array]::IndexOf($Target, $_.Target) } }, @{ Expression = { $severityOrder[$_.Severity] } }, Rule, Vault, Title)

    if (-not $NoSummary) {
        Write-Host ''
        $archived = @($items | Where-Object { [string]$_.state -eq 'ARCHIVED' }).Count
        Write-Host ("Checked {0} item(s), {1} archived, for: {2}" -f $items.Count, $archived, ($Target -join ', '))
        if ($sorted.Count -eq 0) {
            Write-Host '[OK] No problems found.'
        }
        else {
            $summary = $sorted |
                Group-Object -Property Target, Severity, Rule |
                ForEach-Object {
                    $first = $_.Group[0]
                    [pscustomobject]@{
                        Target   = $first.Target
                        Severity = $first.Severity
                        Rule     = $first.Rule
                        Findings = $_.Count
                        Items    = @($_.Group | Select-Object -ExpandProperty ItemId -Unique).Count
                    }
                }
            Write-Host (($summary | Format-Table -AutoSize | Out-String).TrimEnd())
        }
        Write-Host ''
    }

    return $sorted
}
