# SOPS secret editing through 1Password (Windows)
#
# `SOPS_AGE_KEY_CMD` does not work with sops.exe on Windows. What does work is
# putting `SOPS_AGE_KEY=op://<vault>/<item>/<field>` in a temporary env file and
# running everything under `op run --env-file=<temp> -- <command>`: 1Password
# resolves the reference into the child's environment and sops reads the Age key
# from there. The reference is supplied by the caller (parameter or the
# SOPS_OP_REFERENCE environment variable); it is never hardcoded, printed or
# logged, and neither are the Age key or any decrypted value.
#
# The helper wraps the repository's own scripts (scripts/validate-sops-secrets.sh
# and scripts/generate-sops-secrets.sh), which are run through Git Bash. Plain
# `bash` on a Windows PATH can resolve to WSL, where mise and SOPS_BIN are
# invisible, so the Git for Windows bash.exe is used explicitly.
#
# See docs/sops-secrets.md for the user-facing guide.

function Invoke-SopsOpNative {
    <#
    .SYNOPSIS
        Run a native executable, optionally feeding stdin and capturing stdout.
    .DESCRIPTION
        Wraps every native call Invoke-SopsOp makes, so tests can mock it
        without 1Password, sops or Git Bash being installed. Without -Capture
        the output is streamed to the host rather than returned.
    .PARAMETER FilePath
        Executable to run.
    .PARAMETER ArgumentList
        Argument array passed verbatim.
    .PARAMETER InputText
        Text written to the process's stdin.
    .PARAMETER Capture
        Return stdout in the result instead of streaming it.
    .PARAMETER RedactOutput
        Stream output but hide the details of sops parse errors, which quote the
        offending plaintext line (`invalid dotenv input line: <line>`). The
        "Press enter to return to the editor" prompt stays visible.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [string]$InputText,

        [Parameter(Mandatory = $false)]
        [switch]$Capture,

        [Parameter(Mandatory = $false)]
        [switch]$RedactOutput
    )

    $output = $null
    # Windows PowerShell 5.1 (and Legacy argument passing) strips embedded double
    # quotes from native arguments, which would turn ["NAME"] into [NAME].
    $argPassing = Get-Variable -Name PSNativeCommandArgumentPassing -ValueOnly -ErrorAction SilentlyContinue
    if ($PSVersionTable.PSVersion -lt [version]'7.3' -or $argPassing -eq 'Legacy') {
        $ArgumentList = @($ArgumentList | ForEach-Object { $_.Replace('"', '\"') })
    }

    if ($RedactOutput) {
        # Windows PowerShell 5.1 turns redirected native stderr into a terminating
        # NativeCommandError under -ErrorAction Stop, which would carry the plaintext
        # line past the filter. Failure is reported through the exit code instead.
        $ErrorActionPreference = 'Continue'
        $redactState = @{ Hiding = $false }
        if ($PSBoundParameters.ContainsKey('InputText')) {
            $InputText | & $FilePath @ArgumentList 2>&1 | ForEach-Object { ConvertTo-SopsRedactedLine -Line "$_" -State $redactState } | Out-Host
        }
        else {
            & $FilePath @ArgumentList 2>&1 | ForEach-Object { ConvertTo-SopsRedactedLine -Line "$_" -State $redactState } | Out-Host
        }
    }
    elseif ($PSBoundParameters.ContainsKey('InputText')) {
        if ($Capture) { $output = $InputText | & $FilePath @ArgumentList }
        else { $InputText | & $FilePath @ArgumentList | Out-Host }
    }
    else {
        if ($Capture) { $output = & $FilePath @ArgumentList }
        else { & $FilePath @ArgumentList | Out-Host }
    }

    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function ConvertTo-SopsRedactedLine {
    <#
    .SYNOPSIS
        Hide the quoted plaintext in a sops parse-error line.
    .PARAMETER State
        Hashtable kept across the lines of one command. sops prints the pasted
        value of a data-format error verbatim, so an escaped multiline value
        arrives as several records; lines between `Input string` and
        `does not match sops' data format` are dropped.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Line,

        [Parameter(Mandatory = $false)]
        [hashtable]$State = @{}
    )

    if ($State.Hiding) {
        if ($Line -match "does not match sops' data format") {
            $State.Hiding = $false
            return "<hidden> does not match sops' data format"
        }
        # Never reset on log-like lines: a pasted value can imitate them. Editor
        # prompts are re-emitted as fixed text so Edit mode stays usable.
        if ($Line -match 'Press enter to return to the editor') {
            return 'Press enter to return to the editor, or Ctrl+C to exit.'
        }
        return
    }

    if ($Line -match '(?i)Input string ' -and $Line -notmatch "does not match sops' data format") {
        $State.Hiding = $true
        return 'Input string <hidden>'
    }

    $Line = $Line -replace '(?is)\berror=".*$', 'error="<details hidden: may quote plaintext>"'
    $Line = $Line -replace '(?is)invalid dotenv input line:.*$', 'invalid dotenv input line: <hidden>'
    $Line = $Line -replace "(?is)Input string .* does not match sops' data format", 'Input string <hidden> does not match sops'' data format'
    # 1Password diagnostics can quote the secret reference.
    $Line -replace '(?i)op://[^\s"'']+', 'op://<hidden>'
}

function Get-SopsGitBashPath {
    <#
    .SYNOPSIS
        Find the Git for Windows bash.exe, never the WSL launcher on PATH.
        On Linux and macOS the bash on PATH is used.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
        $bash = Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($bash) { return $bash.Source }
        return $null
    }

    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs' })) |
        Where-Object { $_ }

    foreach ($root in $roots) {
        $candidate = Join-Path $root 'Git\bin\bash.exe'
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return $null
}

function Get-SopsOpConfirmation {
    <#
    .SYNOPSIS
        Ask the user to confirm the 1Password disclosure. Split out so tests can mock it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $answer = Read-Host 'Proceed? [y/N]'
    return ($answer -match '^(y|yes)$')
}

function Invoke-SopsOpStep {
    <#
    .SYNOPSIS
        Run one command under `op run --env-file=<temp> --`.
    .DESCRIPTION
        Throws on a non-zero exit code. The failure message carries only the step
        name and exit code, and the step is never retried automatically.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [string]$EnvFile,

        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [string]$InputText
    )

    Write-Host ">> $Name" -ForegroundColor Cyan

    # Every step redacts: sops quotes malformed dotenv lines, in any mode, when it
    # loads a file that carries accidentally pasted plaintext.
    $opArgs = @('run', "--env-file=$EnvFile", '--', $FilePath) + $ArgumentList
    $native = @{ FilePath = 'op'; ArgumentList = $opArgs; RedactOutput = $true }
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $native.InputText = $InputText
    }

    $result = Invoke-SopsOpNative @native
    if ($result.ExitCode -ne 0) {
        throw "Step '$Name' failed with exit code $($result.ExitCode). Not retrying; fix the cause and run the command again."
    }
}

function Test-SopsRemovedKey {
    <#
    .SYNOPSIS
        Show `git diff --stat` for a file and check that removed keys appear only as removed lines.
    .DESCRIPTION
        Never prints diff content or values. Returns $true when every key is gone
        from the file and none shows up as an added line. A key without a removed
        line in the diff was not committed before; that is reported but passes.
        Must run with the repository root as the current location.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$File,

        [Parameter(Mandatory = $true)]
        [string[]]$Key
    )

    # --no-ext-diff/--no-textconv: a configured SOPS diff driver would run outside `op run` and fail.
    $stat = Invoke-SopsOpNative -FilePath 'git' -ArgumentList @('diff', '--no-ext-diff', '--no-textconv', '--stat', '--', $File)
    if ($stat.ExitCode -ne 0) {
        Write-Warning "git diff --stat failed (exit code $($stat.ExitCode)); skipping the removed-key check."
        return $false
    }

    $diff = Invoke-SopsOpNative -FilePath 'git' -ArgumentList @('diff', '--no-ext-diff', '--no-textconv', '-U0', '--', $File) -Capture
    if ($diff.ExitCode -ne 0) {
        Write-Warning "git diff failed (exit code $($diff.ExitCode)); skipping the removed-key check."
        return $false
    }
    $lines = @($diff.Output | ForEach-Object { "$_" })
    $current = Get-Content -LiteralPath $File -Raw

    $ok = $true
    foreach ($name in $Key) {
        $escaped = [regex]::Escape($name)
        # Key names are case-sensitive: OLD_KEY and old_key are distinct SOPS keys.
        $removed = @($lines | Where-Object { $_ -cmatch "^-$escaped=" }).Count
        $added = @($lines | Where-Object { $_ -cmatch "^\+$escaped=" }).Count
        $present = $current -cmatch "(?m)^$escaped="
        if ($present -or $added -gt 0) {
            Write-Host "[FAIL] $name is still present in $File." -ForegroundColor Red
            $ok = $false
        }
        elseif ($removed -gt 0) {
            Write-Host "[OK] $name appears only as a removed line in the diff." -ForegroundColor Green
        }
        else {
            Write-Host "[INFO] $name is absent from $File, but the diff has no removed line for it (it was not committed before)." -ForegroundColor Yellow
        }
    }

    return $ok
}

function Invoke-SopsOp {
    <#
    .SYNOPSIS
        Edit, generate, validate or remove keys from a SOPS-encrypted dotenv file using an Age key stored in 1Password.

    .DESCRIPTION
        Prints a disclosure of what will touch 1Password and which files change,
        asks for confirmation, then runs the steps under
        `op run --env-file=<temp> --`, where the temp env file holds
        `SOPS_AGE_KEY=<op:// reference>`. The temp env file and the SOPS_BIN /
        SOPS_EDITOR variables are cleaned up (restored to their previous values)
        in a finally block, even on failure. SOPS_AGE_KEY_CMD is cleared for the
        run, because it does not work with sops.exe on Windows. A failed step is
        never retried.

        Modes:
          Edit      `sops edit` in VS Code (`code --wait`), then the repo
                    validator when -Variable is given. The editor file is
                    plaintext under %TEMP%\<digits>\; keep it out of VS Code
                    Local History (see docs/sops-secrets.md). A -Variable key
                    the file does not have yet opens as an empty `NAME=` line
                    at the end of the editor buffer; a line still empty when
                    the editor closes is dropped before sops re-encrypts, so no
                    empty placeholder is ever saved. The placeholders exist only
                    in sops's own temp file (an editor hook adds and removes
                    them), so there is no extra plaintext file or op call.
          Generate  Add the GENERATE sentinel for each missing NAME=BYTES
                    variable (`sops set --value-stdin`), run
                    scripts/generate-sops-secrets.sh, then the validator.
                    Existing values are preserved.
          Unset     Remove the keys named in -Remove (`sops unset`, no plaintext
                    file and no editor), then run the validator when -Variable
                    is given. -ShowDiff adds `git diff --stat` and checks that
                    each removed key appears only as a removed line.
          Validate  Run scripts/validate-sops-secrets.sh only.

        The Age key, decrypted values and the op:// reference are never printed.

    .PARAMETER File
        The encrypted dotenv file, relative to -RepoRoot (e.g. services/app/secret.sops.env).
        It must exist; new files are created once with sops so the repository's
        .sops.yaml creation rules choose the recipients.

    .PARAMETER Reference
        The 1Password secret reference holding the Age key (op://<vault>/<item>/<field>).
        Defaults to the SOPS_OP_REFERENCE environment variable, which holds the
        reference without the op:// prefix (the full form is accepted too).

    .PARAMETER Mode
        Edit (default), Generate, Unset or Validate.

    .PARAMETER Variable
        Edit/Unset/Validate: variable names the validator must find. In Edit
        mode, names missing from the file are pre-filled as empty NAME= lines
        in the editor. Generate: NAME=BYTES specs (16 to 1024 bytes). Required
        for Generate and Validate.

    .PARAMETER Remove
        Unset mode only: variable names to remove from the file. They must exist
        in the file and may not also be listed in -Variable.

    .PARAMETER ShowDiff
        Unset mode only: after the changes, print `git diff --stat` for the file
        and check that every removed key shows only as a removed line.

    .PARAMETER RepoRoot
        Repository that contains the scripts/ helpers. Defaults to the current directory.

    .PARAMETER Force
        Skip the confirmation prompt after the disclosure is printed.

    .EXAMPLE
        Invoke-SopsOp -File services/app/secret.sops.env -Variable DB_PASSWORD -Reference $ref

        Opens the file in VS Code. If DB_PASSWORD is not in the file yet, the
        editor shows an empty DB_PASSWORD= line to fill in.

    .EXAMPLE
        Invoke-SopsOp -Mode Generate -File services/app/secret.sops.env -Variable DB_PASSWORD=32

    .EXAMPLE
        Invoke-SopsOp -Mode Unset -File services/app/secret.sops.env -Remove OLD_TOKEN -Variable DB_PASSWORD -ShowDiff
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$File,

        [Parameter(Mandatory = $false)]
        [string]$Reference,

        [Parameter(Mandatory = $false)]
        [ValidateSet('Edit', 'Generate', 'Unset', 'Validate')]
        [string]$Mode = 'Edit',

        [Parameter(Mandatory = $false)]
        [string[]]$Variable = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$Remove = @(),

        [Parameter(Mandatory = $false)]
        [switch]$ShowDiff,

        [Parameter(Mandatory = $false)]
        [string]$RepoRoot = (Get-Location).Path,

        [Parameter(Mandatory = $false)]
        [switch]$Force
    )

    if (-not $Reference) {
        $Reference = $env:SOPS_OP_REFERENCE
        # The per-machine default is stored without the op:// scheme so that
        # unrelated `op run` calls do not resolve it; accept the full form too.
        if ($Reference -and $Reference -notmatch '^\s*op://') {
            $Reference = "op://$($Reference.Trim())"
        }
    }
    if (-not $Reference) {
        throw ('No 1Password reference is configured for the SOPS Age key. ' +
            'Ask the user to configure it once on this machine, then open a new terminal: ' +
            "(1) run 'chezmoi init --prompt' and enter the op://<vault>/<item>/<field> reference when asked " +
            '(skipping the prompt leaves it unset); or ' +
            "(2) run: [Environment]::SetEnvironmentVariable('SOPS_OP_REFERENCE', '<vault>/<item>/<field>', 'User') (the reference without the op:// prefix). " +
            'For a single call, pass -Reference instead. See docs/sops-secrets.md.')
    }
    if ($Reference -notmatch '^op://[^/]+/[^/]+/.+$' -or $Reference -match '["$\r\n]') {
        throw 'The 1Password reference must look like op://<vault>/<item>/<field> and may not contain quotes, $ or line breaks.'
    }

    if ($Mode -in @('Generate', 'Validate') -and $Variable.Count -eq 0) {
        throw "-Variable is required for -Mode $Mode."
    }
    if ($Mode -eq 'Unset' -and $Remove.Count -eq 0) {
        throw '-Remove is required for -Mode Unset.'
    }
    if ($Mode -ne 'Unset' -and ($Remove.Count -gt 0 -or $ShowDiff)) {
        throw '-Remove and -ShowDiff can only be used with -Mode Unset.'
    }

    # `op run` resolves every op:// value in the inherited environment, not only
    # the env file, so an unrelated reference would be read and passed to the child.
    # SOPS_OP_REFERENCE is exempt: it is removed from the environment for the op calls.
    $inherited = @(Get-ChildItem -Path Env: | Where-Object {
            $_.Value -match '^\s*op://' -and $_.Name -ne 'SOPS_OP_REFERENCE'
        } | ForEach-Object { $_.Name })
    if ($inherited.Count -gt 0) {
        throw "Environment variable(s) hold other 1Password references that 'op run' would also resolve: $($inherited -join ', '). Unset them for this session and run the command again."
    }

    $names = @()
    $generateSpecs = @()
    foreach ($item in $Variable) {
        if ($Mode -eq 'Generate') {
            if ($item -notmatch '^([A-Za-z_][A-Za-z0-9_]*)=(\d+)$' -or [int]$Matches[2] -lt 16 -or [int]$Matches[2] -gt 1024) {
                throw "Generate variables must be NAME=BYTES with 16 to 1024 bytes (got '$item')."
            }
            $names += $Matches[1]
            $generateSpecs += $item
        }
        else {
            if ($item -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
                throw "Invalid variable name '$item'."
            }
            $names += $item
        }
    }

    $removeNames = @()
    foreach ($item in $Remove) {
        if ($item -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            throw "Invalid variable name '$item' in -Remove."
        }
        if ($names -ccontains $item) {
            throw "'$item' is in both -Remove and -Variable; the validator would fail on a removed key."
        }
        # A repeated name would make the second `sops unset` fail after the first removed the key.
        if ($removeNames -cnotcontains $item) {
            $removeNames += $item
        }
    }

    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot -ErrorAction Stop).Path
    $targetPath = Join-Path $RepoRoot $File
    if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
        # New files are not created here: the repository's .sops.yaml creation rules
        # must pick the recipients, which is worth a deliberate first step.
        throw ("File not found: $File. Invoke-SopsOp does not create new secret files. " +
            "Create it once with sops from the repository root (e.g. 'sops edit $File' with your .sops.yaml creation rules), " +
            'replace the example content, then run Invoke-SopsOp again. See docs/sops-secrets.md.')
    }
    $targetText = Get-Content -LiteralPath $targetPath -Raw
    if ($targetText -notmatch '(?m)^sops_version=') {
        throw "$File does not look like a SOPS-encrypted dotenv file; refusing to continue."
    }
    foreach ($name in $removeNames) {
        if ($targetText -cnotmatch "(?m)^$([regex]::Escape($name))=") {
            throw "$name is not present in $File; nothing to remove."
        }
    }

    $needsScripts = ($Mode -in @('Generate', 'Validate')) -or ($names.Count -gt 0)
    $validator = 'scripts/validate-sops-secrets.sh'
    $generator = 'scripts/generate-sops-secrets.sh'
    if ($needsScripts) {
        $required = @($validator)
        if ($Mode -eq 'Generate') {
            $required += $generator
        }
        foreach ($relative in $required) {
            if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot $relative))) {
                throw "$relative not found under $RepoRoot."
            }
        }
    }

    if (-not (Get-Command op -ErrorAction SilentlyContinue)) {
        throw 'The 1Password CLI (op) was not found on PATH.'
    }

    $sopsPath = $null
    # Resolve sops from the target repository's mise configuration, not the caller's directory.
    Push-Location $RepoRoot
    try {
        $sopsResult = Invoke-SopsOpNative -FilePath 'mise' -ArgumentList @('which', 'sops') -Capture
    }
    finally {
        Pop-Location
    }
    if ($sopsResult.ExitCode -eq 0 -and $sopsResult.Output) {
        $sopsPath = (@($sopsResult.Output)[0]).ToString().Trim()
    }
    if (-not $sopsPath) {
        throw "Could not resolve sops with 'mise which sops'. Run 'mise install' in the repository first."
    }
    $sopsPath = $sopsPath.Replace('\', '/')

    $bashPath = $null
    if ($needsScripts) {
        $bashPath = Get-SopsGitBashPath
        if (-not $bashPath) {
            throw 'Git Bash (Git\bin\bash.exe) was not found. Install Git for Windows; plain bash may resolve to WSL and cannot be used.'
        }
    }

    $fileArg = $File.Replace('\', '/')

    # Edit mode: keys named in -Variable but absent from the file are offered as
    # empty NAME= lines inside the sops editor buffer (see Scripts/Invoke-SopsPlaceholderEditor.ps1).
    $placeholderKeys = @()
    $editorCommand = 'code --wait'
    if ($Mode -eq 'Edit') {
        foreach ($name in $names) {
            if ($placeholderKeys -cnotcontains $name -and $targetText -cnotmatch "(?m)^$([regex]::Escape($name))=") {
                $placeholderKeys += $name
            }
        }
    }
    if ($placeholderKeys.Count -gt 0) {
        $hostExe = if ($PSVersionTable.PSEdition -ne 'Core') { Join-Path $PSHOME 'powershell.exe' }
        elseif ($IsWindows) { Join-Path $PSHOME 'pwsh.exe' }
        else { Join-Path $PSHOME 'pwsh' }
        if (-not (Test-Path -LiteralPath $hostExe -PathType Leaf)) {
            $hostExe = (Get-Process -Id $PID).Path
        }
        $hookScript = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../Scripts/Invoke-SopsPlaceholderEditor.ps1'))
        if (-not (Test-Path -LiteralPath $hookScript -PathType Leaf)) {
            throw "The sops placeholder editor hook was not found at $hookScript."
        }
        # sops splits SOPS_EDITOR like a POSIX shell; single quotes keep Windows paths literal.
        if ($hostExe.Contains("'") -or $hookScript.Contains("'")) {
            Write-Warning "The PowerShell or module path contains a single quote, which SOPS_EDITOR cannot carry; add $($placeholderKeys -join ', ') in the editor yourself."
            $placeholderKeys = @()
        }
        else {
            $editorCommand = "'$hostExe' -NoLogo -NoProfile -NonInteractive -File '$hookScript' $($placeholderKeys -join ',') code --wait"
        }
    }

    $missingSentinels = @()
    if ($Mode -eq 'Generate') {
        foreach ($spec in $generateSpecs) {
            $name = $spec.Split('=')[0]
            if ($targetText -cnotmatch "(?m)^$([regex]::Escape($name))=") {
                $missingSentinels += $name
            }
        }
    }

    $opCalls = switch ($Mode) {
        'Edit' { 1 + $(if ($names.Count -gt 0) { 1 } else { 0 }) }
        'Generate' { $missingSentinels.Count + 2 }
        'Unset' { $removeNames.Count + $(if ($names.Count -gt 0) { 1 } else { 0 }) }
        'Validate' { 1 }
    }

    Write-Host ''
    Write-Host '== 1Password access disclosure ==' -ForegroundColor Yellow
    Write-Host "  - The 1Password CLI will run $opCalls time(s) via 'op run'; each run can show an authorization prompt."
    Write-Host '  - The CLI authorization is broad (your whole account), but this command only reads the one configured Age key reference. Nothing in 1Password is created, changed or deleted.'
    switch ($Mode) {
        'Edit' {
            Write-Host "  - $File opens in VS Code via sops as a PLAINTEXT temp file under %TEMP%; close the editor to re-encrypt it."
            Write-Host "  - Changed file: $File (re-encrypted in place)."
            if ($placeholderKeys.Count -gt 0) {
                Write-Host "  - Not yet in the file: $($placeholderKeys -join ', '). They open as empty NAME= lines in the editor; fill in the values. A line left empty is dropped before sops re-encrypts, so no empty placeholder is saved."
            }
            # Static reminder only: the user's VS Code settings are never read or changed.
            Write-Host "  - Note: VS Code Local History can keep a copy of the plaintext temp file. Make sure workbench.localHistory.exclude covers $(Split-Path -Leaf $File) in the settings of the window that opens it: the active profile's user settings, or the repository workspace settings only if the file opens in that workspace window (see docs/sops-secrets.md)."
        }
        'Generate' {
            Write-Host "  - Changed file: $File (GENERATE sentinels added for missing variables, random values written encrypted; existing values are preserved)."
        }
        'Unset' {
            Write-Host "  - Removes $($removeNames -join ', ') from $File via 'sops unset' (re-encrypted in place). No plaintext temp file and no editor are used."
            if ($ShowDiff) {
                Write-Host '  - Afterwards: git diff --stat for the file and a check that each removed key shows only as a removed line. No values are printed.'
            }
        }
        'Validate' {
            Write-Host '  - No file is changed. Only variable names and error text are printed.'
        }
    }
    Write-Host '  - A failed step is not retried automatically.'
    Write-Host ''

    if (-not $Force -and -not (Get-SopsOpConfirmation)) {
        Write-Host '[SKIP] Cancelled; 1Password was not accessed.' -ForegroundColor Yellow
        return
    }

    $envFile = Join-Path ([System.IO.Path]::GetTempPath()) ("sops-op-$([guid]::NewGuid().ToString('N')).env")
    $savedBin = $env:SOPS_BIN
    $savedEditor = $env:SOPS_EDITOR
    $savedKeyCmd = $env:SOPS_AGE_KEY_CMD
    $savedOpRef = $env:SOPS_OP_REFERENCE

    Push-Location $RepoRoot
    try {
        [System.IO.File]::WriteAllText($envFile, "SOPS_AGE_KEY=`"$Reference`"`n", (New-Object System.Text.UTF8Encoding($false)))
        $env:SOPS_BIN = $sopsPath
        Remove-Item Env:SOPS_AGE_KEY_CMD -ErrorAction SilentlyContinue
        # Keep the saved default out of the children's environment so -Reference wins
        # and the default is never resolved by `op run`.
        Remove-Item Env:SOPS_OP_REFERENCE -ErrorAction SilentlyContinue

        $validate = {
            Invoke-SopsOpStep -Name 'Validate secrets' -EnvFile $envFile -FilePath $bashPath `
                -ArgumentList (@($validator, $fileArg) + $names)
        }

        switch ($Mode) {
            'Edit' {
                $env:SOPS_EDITOR = $editorCommand
                Invoke-SopsOpStep -Name 'Edit secrets with sops' -EnvFile $envFile -FilePath $sopsPath `
                    -ArgumentList @('edit', '--input-type', 'dotenv', '--output-type', 'dotenv', $fileArg)
                if ($names.Count -gt 0) {
                    & $validate
                }
                else {
                    Write-Host '[SKIP] No -Variable given; validation skipped.' -ForegroundColor Yellow
                }
            }
            'Generate' {
                foreach ($name in $missingSentinels) {
                    Invoke-SopsOpStep -Name "Add GENERATE sentinel for $name" -EnvFile $envFile -FilePath $sopsPath `
                        -ArgumentList @('set', '--value-stdin', '--input-type', 'dotenv', '--output-type', 'dotenv', $fileArg, "[""$name""]") `
                        -InputText '"GENERATE"'
                }
                Invoke-SopsOpStep -Name 'Generate random values' -EnvFile $envFile -FilePath $bashPath `
                    -ArgumentList (@($generator, $fileArg) + $generateSpecs)
                & $validate
            }
            'Unset' {
                foreach ($name in $removeNames) {
                    Invoke-SopsOpStep -Name "Remove $name with sops" -EnvFile $envFile -FilePath $sopsPath `
                        -ArgumentList @('unset', '--input-type', 'dotenv', '--output-type', 'dotenv', $fileArg, "[""$name""]")
                }
                if ($names.Count -gt 0) {
                    & $validate
                }
                else {
                    Write-Host '[SKIP] No -Variable given; validation skipped.' -ForegroundColor Yellow
                }
                if ($ShowDiff -and -not (Test-SopsRemovedKey -File $fileArg -Key $removeNames)) {
                    throw "The removed-key check failed for $File. Review it with git diff before committing."
                }
            }
            'Validate' {
                & $validate
            }
        }

        Write-Host "[OK] $Mode finished for $File" -ForegroundColor Green
    }
    finally {
        Pop-Location
        Remove-Item -LiteralPath $envFile -Force -ErrorAction SilentlyContinue
        foreach ($entry in @(@('SOPS_BIN', $savedBin), @('SOPS_EDITOR', $savedEditor), @('SOPS_AGE_KEY_CMD', $savedKeyCmd), @('SOPS_OP_REFERENCE', $savedOpRef))) {
            if ($null -eq $entry[1]) {
                Remove-Item -LiteralPath "Env:$($entry[0])" -ErrorAction SilentlyContinue
            }
            else {
                Set-Item -LiteralPath "Env:$($entry[0])" -Value $entry[1]
            }
        }
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCAHj59pXdJFUI4V
# fEt88tC377ox8cxChpog4fvariLFJaCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCDoxS7RkNykNX2q8bBq02OVCn9muZX+V1rCF4MTMPFSTTANBgkqhkiG
# 9w0BAQEFAASCAgBANOmI1IwxlSWpWeE5EKJzRPVkHm3U5oX8pigzppgyOvxJB743
# v+7k8MUgghtoUGVw0YGCUx+Kyg+EjPQbRtZdUguDYmTp7+SdYXImd5A9qNsm52au
# eIZteg73wm1E7KDPHqM47Ea1E8uUr5HAzATrFaX7ONz39powxxwYEyFW+xFTnvbT
# zOx390zteb04MyqlCG4sQFXR3yWIl9dtTWKjulAoODhJc6Bv6NPsmamEFMQgEwWP
# cd2TDC5Mh0WyGjoc1kmwX6sulnF3rZzX22nGKfuCXf1e6K6rGITidvEVZHnN/ISI
# FI937Yxz3Zhhj938TKl3op6TvOe6av7tmuJpVpq5J+5FYGkdi8WY0uGlkWu/gps0
# RyeDm7JLhOPrb2VP3uwhlPgoQfJbEqjZe7ctNeLrx1DyXOyNPYYYoQoT7qVF/lgN
# EHUxEhjYZh3HHpraW1WqwA69uNc7uZyDbGkjMNMr0GUQKdJxAPGNu0CBLH3X/MBE
# Pu3LBOgAhYnjwKPEfpHuS0nybjytV5nq/F3AMgxOLPPpxkmESu6MZiSS4eF2wqCy
# nsO3DgeTE1yzk1my47Mr5n0tnu3X4pwjQ4O36nLgH9QOsWMmHDicuANrOK1jDlS1
# ++6e6vJfSuzz93pfW7kw44fuQNCEWJ2KgOo07gOr4M9bhHS+Pn7zZDf0QqGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMTYyMDIyMDVaMC8GCSqGSIb3DQEJBDEi
# BCDR4UYz/3rL5kA12b3ehdC5uADhL+6kegK+4h22KVav3jANBgkqhkiG9w0BAQEF
# AASCAgAAIBOxkODm4Mt2RtLGA6zCMT+ocpN5a2oo0t+ppiHoZrWIzMgZ5E5cPWDz
# bE7Zpi+6YTr5eOciyZZro6kTk57lp2yI2n/qgTD17RJ07CU25jZaiJWSQ5Ue7rBJ
# Qhq87b4Xo7oMayePMC52c6xMS/r0+2C+F8mG8xzpEzuiOCv15B0Djs/lz+vu8bg8
# jwi0SDGQPDDxZSPnBa1V+QiCNuH4A7LPleCzrUq1DbZcS/prOIu4vZmm5tiA8xAe
# iuLczFcjzZMs2lFl+dN9IxC7KejI2LyOA6w72FLG4+FFnSWm/GlQ66SUS0FmI8z5
# jyUfO9r9R550YcmRnCHC0RyTs+qaedp1JMU5eBmiq1oYS+X0pVo9VoT8Kf5UrpXC
# RZdeyxXo1GkPRKu5P13M9Em81wlM/9bD3XRbaJlCbw2NNlmnxGaTrQk4uasUFjRe
# MATvXuW6UDt0B3VF+FijXrkAidDNoQ600d5MEwnXM1kx3ZhFhOGC9wMZACjfJDhO
# uijBULl4VEWbInmnfez86ywrHHgaevrFDxE3Mb8G/ed4ck4swiJ/RIeOhM+G9Mqq
# IuELSQRQlm6ZnL6vsJa2lcXMWjkG8Jthf7KAbDI/r3NmxOinDgaYzDtGjXrTmjL4
# ZHG0bnfevz+PLo9cHgIMhHhMjJxo9I23mELS5utAmiVWs/qA4g==
# SIG # End signature block
