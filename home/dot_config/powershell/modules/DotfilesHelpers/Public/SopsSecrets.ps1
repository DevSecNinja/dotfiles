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
        [switch]$Capture
    )

    $output = $null
    # Windows PowerShell 5.1 (and Legacy argument passing) strips embedded double
    # quotes from native arguments, which would turn ["NAME"] into [NAME].
    $argPassing = Get-Variable -Name PSNativeCommandArgumentPassing -ValueOnly -ErrorAction SilentlyContinue
    if ($PSVersionTable.PSVersion -lt [version]'7.3' -or $argPassing -eq 'Legacy') {
        $ArgumentList = @($ArgumentList | ForEach-Object { $_.Replace('"', '\"') })
    }

    if ($PSBoundParameters.ContainsKey('InputText')) {
        if ($Capture) { $output = $InputText | & $FilePath @ArgumentList }
        else { $InputText | & $FilePath @ArgumentList | Out-Host }
    }
    else {
        if ($Capture) { $output = & $FilePath @ArgumentList }
        else { & $FilePath @ArgumentList | Out-Host }
    }

    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Get-SopsGitBashPath {
    <#
    .SYNOPSIS
        Find the Git for Windows bash.exe, never the WSL launcher on PATH.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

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

    $opArgs = @('run', "--env-file=$EnvFile", '--', $FilePath) + $ArgumentList
    $native = @{ FilePath = 'op'; ArgumentList = $opArgs }
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $native.InputText = $InputText
    }

    $result = Invoke-SopsOpNative @native
    if ($result.ExitCode -ne 0) {
        throw "Step '$Name' failed with exit code $($result.ExitCode). Not retrying; fix the cause and run the command again."
    }
}

function Invoke-SopsOp {
    <#
    .SYNOPSIS
        Edit, generate or validate a SOPS-encrypted dotenv file using an Age key stored in 1Password.

    .DESCRIPTION
        Prints a disclosure of what will touch 1Password and which files change,
        asks for confirmation, then runs the steps under
        `op run --env-file=<temp> --`, where the temp env file holds
        `SOPS_AGE_KEY=<op:// reference>`. The temp env file and the SOPS_BIN /
        SOPS_EDITOR variables are cleaned up (restored to their previous values)
        in a finally block, even on failure. A failed step is never retried.

        Modes:
          Edit      `sops edit` in VS Code (`code --wait`), then the repo
                    validator when -Variable is given. The editor file is
                    plaintext under %TEMP%\<digits>\; see
                    Set-VSCodeLocalHistoryExclude for keeping it out of VS Code
                    Local History.
          Generate  Add the GENERATE sentinel for each missing NAME=BYTES
                    variable (`sops set --value-stdin`), run
                    scripts/generate-sops-secrets.sh, then the validator.
                    Existing values are preserved.
          Validate  Run scripts/validate-sops-secrets.sh only.

        The Age key, decrypted values and the op:// reference are never printed.

    .PARAMETER File
        The encrypted dotenv file, relative to -RepoRoot (e.g. services/app/secret.sops.env).

    .PARAMETER Reference
        The 1Password secret reference holding the Age key (op://<vault>/<item>/<field>).
        Defaults to the SOPS_OP_REFERENCE environment variable.

    .PARAMETER Mode
        Edit (default), Generate or Validate.

    .PARAMETER Variable
        Edit/Validate: variable names the validator must find. Generate:
        NAME=BYTES specs (16 to 1024 bytes). Required for Generate and Validate.

    .PARAMETER RepoRoot
        Repository that contains the scripts/ helpers. Defaults to the current directory.

    .PARAMETER Force
        Skip the confirmation prompt after the disclosure is printed.

    .EXAMPLE
        Invoke-SopsOp -File services/app/secret.sops.env -Variable DB_PASSWORD -Reference $ref

    .EXAMPLE
        Invoke-SopsOp -Mode Generate -File services/app/secret.sops.env -Variable DB_PASSWORD=32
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
        [ValidateSet('Edit', 'Generate', 'Validate')]
        [string]$Mode = 'Edit',

        [Parameter(Mandatory = $false)]
        [string[]]$Variable = @(),

        [Parameter(Mandatory = $false)]
        [string]$RepoRoot = (Get-Location).Path,

        [Parameter(Mandatory = $false)]
        [switch]$Force
    )

    if (-not $Reference) {
        $Reference = $env:SOPS_OP_REFERENCE
    }
    if (-not $Reference) {
        throw 'No 1Password reference given. Pass -Reference or set SOPS_OP_REFERENCE (op://<vault>/<item>/<field>).'
    }
    if ($Reference -notmatch '^op://[^/]+/[^/]+/.+$' -or $Reference -match '["$\r\n]') {
        throw 'The 1Password reference must look like op://<vault>/<item>/<field> and may not contain quotes, $ or line breaks.'
    }

    if ($Mode -in @('Generate', 'Validate') -and $Variable.Count -eq 0) {
        throw "-Variable is required for -Mode $Mode."
    }

    # `op run` resolves every op:// value in the inherited environment, not only
    # the env file, so an unrelated reference would be read and passed to the child.
    $inherited = @(Get-ChildItem -Path Env: | Where-Object {
            $_.Value -match '^\s*op://' -and -not ($_.Name -eq 'SOPS_OP_REFERENCE' -and $_.Value -ceq $Reference)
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

    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot -ErrorAction Stop).Path
    $targetPath = Join-Path $RepoRoot $File
    if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
        throw "File not found: $File"
    }
    $targetText = Get-Content -LiteralPath $targetPath -Raw
    if ($targetText -notmatch '(?m)^sops_version=') {
        throw "$File does not look like a SOPS-encrypted dotenv file; refusing to continue."
    }

    $needsScripts = ($Mode -ne 'Edit') -or ($names.Count -gt 0)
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
    $missingSentinels = @()
    if ($Mode -eq 'Generate') {
        foreach ($spec in $generateSpecs) {
            $name = $spec.Split('=')[0]
            if ($targetText -notmatch "(?m)^$([regex]::Escape($name))=") {
                $missingSentinels += $name
            }
        }
    }

    $opCalls = switch ($Mode) {
        'Edit' { 1 + $(if ($names.Count -gt 0) { 1 } else { 0 }) }
        'Generate' { $missingSentinels.Count + 2 }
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
            # Each installation is checked on its own: another editor's exclusion
            # says nothing about the one `code` launches.
            $installs = @(Get-VSCodeUserSettingsPath | Where-Object { Test-Path -LiteralPath (Split-Path -Parent $_) -PathType Container })
            $unprotected = if ($installs.Count -eq 0) { @('(no VS Code user settings found)') }
            else { @($installs | Where-Object { -not (Test-VSCodeLocalHistoryExcluded -SettingsPath $_ -Pattern '**/secret*.sops.env') }) }
            foreach ($location in $unprotected) {
                Write-Warning "VS Code Local History is not excluded for secret*.sops.env in $location, so the plaintext editor file may be kept in %APPDATA%\Code\User\History. To add the exclusion, run: pwsh -NoProfile -File `"`$(chezmoi source-path)\.chezmoiscripts\windows\run_onchange_50-set-vscode-local-history-exclude.ps1`" (see docs/sops-secrets.md)."
            }
        }
        'Generate' {
            Write-Host "  - Changed file: $File (GENERATE sentinels added for missing variables, random values written encrypted; existing values are preserved)."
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

    Push-Location $RepoRoot
    try {
        [System.IO.File]::WriteAllText($envFile, "SOPS_AGE_KEY=`"$Reference`"`n", (New-Object System.Text.UTF8Encoding($false)))
        $env:SOPS_BIN = $sopsPath

        $validate = {
            Invoke-SopsOpStep -Name 'Validate secrets' -EnvFile $envFile -FilePath $bashPath `
                -ArgumentList (@($validator, $fileArg) + $names)
        }

        switch ($Mode) {
            'Edit' {
                $env:SOPS_EDITOR = 'code --wait'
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
            'Validate' {
                & $validate
            }
        }

        Write-Host "[OK] $Mode finished for $File" -ForegroundColor Green
    }
    finally {
        Pop-Location
        Remove-Item -LiteralPath $envFile -Force -ErrorAction SilentlyContinue
        foreach ($entry in @(@('SOPS_BIN', $savedBin), @('SOPS_EDITOR', $savedEditor))) {
            if ($null -eq $entry[1]) {
                Remove-Item -LiteralPath "Env:$($entry[0])" -ErrorAction SilentlyContinue
            }
            else {
                Set-Item -LiteralPath "Env:$($entry[0])" -Value $entry[1]
            }
        }
    }
}
