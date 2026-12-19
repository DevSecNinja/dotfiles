#Requires -Version 5.1
<#
.SYNOPSIS
    End-to-end Pester tests for Invoke-SopsOp with the real sops binary.

.DESCRIPTION
    Only 1Password is faked. A stub `op` (and `mise`, and `code` as the sops
    editor) is placed first on PATH. The `op` stub resolves the op:// reference
    in the temp env file from a test-only map and runs the command, so
    everything else is real: sops, age, Git Bash, git, the temp env file and the
    cleanup. Each test uses a throwaway age key, a throwaway git repository and
    a private TEMP folder. The reference and every secret below are fake.

    Invoke-SopsOp runs in a child PowerShell process so that everything it and
    the native tools print can be captured and checked for leaks.

    The tests are tagged E2E and skip (with a reason) when sops, age-keygen,
    git or bash are missing. Set SOPS_E2E_REQUIRED=1 (as CI does) to fail
    instead of skipping. Install the tools with `mise install sops age`.
#>

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'fixtures/sops/Get-SopsE2ETools.ps1')
    $discoveryRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $discoveryTools = Get-SopsE2ETools -RepoRoot $discoveryRoot
    $e2eSkip = [bool]$discoveryTools.Reason -and ($env:SOPS_E2E_REQUIRED -ne '1')
    if ($e2eSkip) {
        Write-Host "[SKIP] Invoke-SopsOp E2E tests: $($discoveryTools.Reason)" -ForegroundColor Yellow
    }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'fixtures/sops/Get-SopsE2ETools.ps1')
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $script:ModulePath = Join-Path $script:RepoRoot 'home/dot_config/powershell/modules/DotfilesHelpers'
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures/sops'
    $script:IsWin = ($PSVersionTable.PSEdition -ne 'Core') -or $IsWindows
    $script:Pwsh = (Get-Process -Id $PID).Path

    $script:Tools = Get-SopsE2ETools -RepoRoot $script:RepoRoot
    if ($script:Tools.Reason) {
        throw "Invoke-SopsOp E2E tests cannot run. $($script:Tools.Reason)"
    }

    $script:Reference = 'op://e2e-vault/e2e-age-key/private'
    $script:EnvNames = @(
        'PATH', 'TEMP', 'TMP', 'TMPDIR', 'SOPS_BIN', 'SOPS_EDITOR', 'SOPS_AGE_KEY', 'SOPS_AGE_KEY_FILE',
        'SOPS_AGE_KEY_CMD', 'SOPS_OP_REFERENCE', 'OP_STUB_MAP', 'OP_STUB_LOG', 'MISE_STUB_SOPS',
        'EDITOR_STUB_ACTION', 'EDITOR_STUB_VALUE', 'EDITOR_STUB_LOG', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM'
    )

    function ConvertTo-E2ELiteral {
        param([string]$Value)
        return "'" + ($Value -replace "'", "''") + "'"
    }

    function Get-E2ENativeArgument {
        param([string]$Value)
        # Windows PowerShell 5.1 strips embedded double quotes from native arguments.
        if ($PSVersionTable.PSVersion -lt [version]'7.3') { return $Value.Replace('"', '\"') }
        return $Value
    }

    function Write-E2EShim {
        param([string]$Directory, [string]$Name, [string]$Script)
        $target = Join-Path $Directory "$Name-stub.sh"
        [System.IO.File]::WriteAllText($target, (Get-Content -LiteralPath (Join-Path $script:Fixtures $Script) -Raw).Replace("`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
        if ($script:IsWin -and $Name -eq 'op') {
            # A .cmd shim would receive native arguments with Legacy quoting and lose the
            # quotes in ["NAME"]; the real op.exe does not. A .ps1 shim receives them intact.
            $ps1 = @(
                '$bashArgs = @(' + (ConvertTo-E2ELiteral $target) + ') + $args'
                '$input | & ' + (ConvertTo-E2ELiteral $script:Tools.Bash) + ' @bashArgs'
                'exit $LASTEXITCODE'
            ) -join "`r`n"
            Set-Content -LiteralPath (Join-Path $Directory 'op.ps1') -Value $ps1 -Encoding ASCII
        }
        elseif ($script:IsWin) {
            $cmd = "@echo off`r`n`"$($script:Tools.Bash)`" `"%~dp0$Name-stub.sh`" %*`r`n"
            [System.IO.File]::WriteAllText((Join-Path $Directory "$Name.cmd"), $cmd, (New-Object System.Text.ASCIIEncoding))
        }
        else {
            $wrapper = Join-Path $Directory $Name
            [System.IO.File]::WriteAllText($wrapper, "#!/usr/bin/env bash`nexec bash `"$target`" `"`$@`"`n", (New-Object System.Text.UTF8Encoding($false)))
            & chmod +x $wrapper
        }
    }

    function Invoke-E2EGit {
        param([string[]]$Arguments)
        $out = & $script:Tools.Git -C $script:Repo @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed: $out" }
    }

    function Invoke-E2ESops {
        # Direct sops call as the test fixture owner, using the throwaway key.
        param([string[]]$Arguments, [string]$InputText)
        $env:SOPS_AGE_KEY = $script:PrivateKey
        try {
            if ($PSBoundParameters.ContainsKey('InputText')) { $out = $InputText | & $script:Tools.Sops @Arguments 2>&1 }
            else { $out = & $script:Tools.Sops @Arguments 2>&1 }
            if ($LASTEXITCODE -ne 0) { throw "sops fixture call failed with exit code $LASTEXITCODE" }
            return $out
        }
        finally {
            Remove-Item Env:SOPS_AGE_KEY -ErrorAction SilentlyContinue
        }
    }

    function Get-E2EDecrypted {
        $values = @{}
        foreach ($line in (Invoke-E2ESops -Arguments @('decrypt', '--input-type', 'dotenv', '--output-type', 'dotenv', $script:SecretFile))) {
            $text = "$line"
            $idx = $text.IndexOf('=')
            if ($idx -gt 0) { $values[$text.Substring(0, $idx)] = $text.Substring($idx + 1) }
        }
        return $values
    }

    function Invoke-E2ESopsOp {
        # Runs Invoke-SopsOp in a child PowerShell so all output can be captured.
        param([hashtable]$Parameters)

        $parts = foreach ($key in $Parameters.Keys) {
            $value = $Parameters[$key]
            if ($value -is [bool]) { if ($value) { "-$key" } }
            elseif ($value -is [array]) { "-$key " + (($value | ForEach-Object { ConvertTo-E2ELiteral "$_" }) -join ',') }
            else { "-$key " + (ConvertTo-E2ELiteral "$value") }
        }
        $script_ = @(
            '$ErrorActionPreference = ''Stop'''
            "Import-Module $(ConvertTo-E2ELiteral $script:ModulePath) -Force -DisableNameChecking"
            "Set-Location -LiteralPath $(ConvertTo-E2ELiteral $script:Repo)"
            'try {'
            "    Invoke-SopsOp -Force $($parts -join ' ')"
            '}'
            'catch {'
            '    [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)")'
            '    exit 1'
            '}'
        ) -join "`n"
        $runner = Join-Path $script:Work 'run.ps1'
        Set-Content -LiteralPath $runner -Value $script_ -Encoding UTF8

        $output = '' | & $script:Pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $runner 2>&1
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | ForEach-Object { "$_" }) -join "`n" }
    }

    function Get-E2EOpLog {
        if (Test-Path -LiteralPath $script:OpLog) { return @(Get-Content -LiteralPath $script:OpLog) }
        return @()
    }

    function Assert-E2ENoLeak {
        param([string]$Text, [string[]]$Extra = @())
        $Text | Should -Not -Match ([regex]::Escape($script:PrivateKey))
        $Text | Should -Not -Match 'AGE-SECRET-KEY'
        $Text | Should -Not -Match ([regex]::Escape($script:Reference))
        $Text | Should -Not -Match 'op://'
        foreach ($secret in $Extra) { $Text | Should -Not -Match ([regex]::Escape($secret)) }
    }
}

AfterAll {
    if ($script:Work -and (Test-Path -LiteralPath $script:Work)) {
        Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Invoke-SopsOp end-to-end (real sops, fake op)' -Tag 'E2E' -Skip:$e2eSkip {
    BeforeEach {
        $script:SavedEnv = @{}
        foreach ($name in $script:EnvNames) { $script:SavedEnv[$name] = [Environment]::GetEnvironmentVariable($name) }
        $script:SavedRefs = @(Get-ChildItem -Path Env: | Where-Object { $_.Value -match '^\s*op://' } | ForEach-Object { , @($_.Name, $_.Value) })
        foreach ($saved in $script:SavedRefs) { Remove-Item -LiteralPath "Env:$($saved[0])" -ErrorAction SilentlyContinue }

        $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) "sops-e2e-$([guid]::NewGuid().ToString('N'))"
        $script:Tmp = Join-Path $script:Work 'tmp'
        $script:Bin = Join-Path $script:Work 'bin'
        $script:Repo = Join-Path $script:Work 'repo'
        New-Item -ItemType Directory -Path $script:Tmp, $script:Bin, (Join-Path $script:Repo 'scripts') -Force | Out-Null

        # Throwaway age key; only the public key and the op stub map ever see it.
        $keyFile = Join-Path $script:Work 'age.key'
        & $script:Tools.AgeKeygen -o $keyFile 2>&1 | Out-Null
        $keyLines = @(Get-Content -LiteralPath $keyFile)
        $script:PrivateKey = ($keyLines | Where-Object { $_ -like 'AGE-SECRET-KEY-*' } | Select-Object -First 1).Trim()
        $publicKey = (($keyLines | Where-Object { $_ -like '# public key:*' } | Select-Object -First 1) -replace '^# public key:\s*', '').Trim()
        Remove-Item -LiteralPath $keyFile -Force

        $script:OpMap = Join-Path $script:Work 'op-map.txt'
        Set-Content -LiteralPath $script:OpMap -Value "$($script:Reference) $($script:PrivateKey)" -Encoding ASCII
        $script:OpLog = Join-Path $script:Work 'op.log'
        $script:EditorLog = Join-Path $script:Work 'editor.log'

        Write-E2EShim -Directory $script:Bin -Name 'op' -Script 'op-stub.sh'
        Write-E2EShim -Directory $script:Bin -Name 'mise' -Script 'mise-stub.sh'
        Write-E2EShim -Directory $script:Bin -Name 'code' -Script 'code-stub.sh'

        $emptyGitConfig = Join-Path $script:Work 'gitconfig'
        Set-Content -LiteralPath $emptyGitConfig -Value '' -Encoding ASCII
        $env:GIT_CONFIG_GLOBAL = $emptyGitConfig
        $env:GIT_CONFIG_NOSYSTEM = '1'
        $env:TEMP = $script:Tmp
        $env:TMP = $script:Tmp
        $env:TMPDIR = $script:Tmp
        $env:PATH = "$($script:Bin)$([System.IO.Path]::PathSeparator)$($script:SavedEnv['PATH'])"
        $env:OP_STUB_MAP = $script:OpMap
        $env:OP_STUB_LOG = $script:OpLog
        $env:EDITOR_STUB_LOG = $script:EditorLog
        $env:MISE_STUB_SOPS = $script:Tools.Sops
        foreach ($name in 'SOPS_BIN', 'SOPS_EDITOR', 'SOPS_AGE_KEY', 'SOPS_AGE_KEY_FILE', 'SOPS_AGE_KEY_CMD', 'SOPS_OP_REFERENCE', 'EDITOR_STUB_ACTION', 'EDITOR_STUB_VALUE') {
            Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
        }

        foreach ($name in 'validate-sops-secrets.sh', 'generate-sops-secrets.sh') {
            $text = (Get-Content -LiteralPath (Join-Path $script:Fixtures $name) -Raw).Replace("`r`n", "`n")
            [System.IO.File]::WriteAllText((Join-Path $script:Repo "scripts/$name"), $text, (New-Object System.Text.UTF8Encoding($false)))
        }

        $plain = Join-Path $script:Work 'plain.env'
        Set-Content -LiteralPath $plain -Value @('DOMAINNAME=example.test', 'API_TOKEN=tok-e2e-abc123', 'OLD_KEY=old-value-e2e-xyz', 'KEEP_ME=keep-value-e2e') -Encoding ASCII
        $script:SecretFile = Join-Path $script:Repo 'secret.sops.env'
        & $script:Tools.Sops encrypt --age $publicKey --input-type dotenv --output-type dotenv --output $script:SecretFile $plain 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not encrypt the fixture file with sops.' }
        Remove-Item -LiteralPath $plain -Force

        Invoke-E2EGit @('init', '-q')
        Invoke-E2EGit @('config', 'user.email', 'e2e@example.test')
        Invoke-E2EGit @('config', 'user.name', 'e2e')
        Invoke-E2EGit @('config', 'commit.gpgsign', 'false')
        Invoke-E2EGit @('add', '-A')
        Invoke-E2EGit @('commit', '-q', '-m', 'fixture')

        $script:Plaintexts = @('tok-e2e-abc123', 'old-value-e2e-xyz', 'keep-value-e2e', 'example.test')
    }

    AfterEach {
        foreach ($name in $script:EnvNames) {
            $value = $script:SavedEnv[$name]
            if ($null -eq $value) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
            else { Set-Item -LiteralPath "Env:$name" -Value $value }
        }
        foreach ($saved in $script:SavedRefs) { Set-Item -LiteralPath "Env:$($saved[0])" -Value $saved[1] }
        if (Test-Path -LiteralPath $script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Context 'Validate mode' {
        It 'passes for present variables and runs everything under op run' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('DOMAINNAME', 'API_TOKEN') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Output | Should -Match '\[OK\] Validate finished'
            Assert-E2ENoLeak -Text $result.Output -Extra $script:Plaintexts
            @(Get-E2EOpLog).Count | Should -Be 1
            (@(Get-E2EOpLog))[0] | Should -Match 'validate-sops-secrets\.sh'
        }

        It 'fails for a missing variable and reports only its name' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('DOMAINNAME', 'NOT_THERE') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'missing variable: NOT_THERE'
            $result.Output | Should -Match "Step 'Validate secrets' failed"
            Assert-E2ENoLeak -Text $result.Output -Extra $script:Plaintexts
            @(Get-E2EOpLog).Count | Should -Be 1 -Because 'a failed step is not retried'
        }

        It 'does not print a pasted plaintext line that sops quotes while loading the file' {
            Add-Content -LiteralPath $script:SecretFile -Value 'pasted-plaintext-leaky2'

            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Not -Match 'leaky2'
            Assert-E2ENoLeak -Text $result.Output -Extra ($script:Plaintexts + 'pasted-plaintext-leaky2')
        }

        It 'does not print a replaced encrypted value that sops quotes as a data-format error' {
            $text = Get-Content -LiteralPath $script:SecretFile -Raw
            $text = $text -replace '(?m)^API_TOKEN=.*$', ('API_TOKEN' + '=pasted-plain-leaky3')
            [System.IO.File]::WriteAllText($script:SecretFile, $text)

            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Not -Match 'leaky3'
        }

        It 'does not print an escaped multiline replaced value that sops quotes' {
            $text = Get-Content -LiteralPath $script:SecretFile -Raw
            $text = $text -replace '(?m)^API_TOKEN=.*$', ('API_TOKEN' + '=multi-leaky4\nsecond-leaky5')
            [System.IO.File]::WriteAllText($script:SecretFile, $text)

            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Not -Match 'leaky4|leaky5'
        }

        It 'fails while a GENERATE sentinel is still unresolved' {
            Invoke-E2ESops -Arguments @('set', '--value-stdin', '--input-type', 'dotenv', '--output-type', 'dotenv', $script:SecretFile, (Get-E2ENativeArgument '["PENDING"]')) -InputText '"GENERATE"' | Out-Null

            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('PENDING') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'unresolved placeholder: PENDING'
        }
    }

    Context 'Unset mode' {
        It 'removes the key with sops unset, keeps the rest and passes the diff check' {
            $result = Invoke-E2ESopsOp @{
                Mode = 'Unset'; File = 'secret.sops.env'; Reference = $script:Reference
                Remove = @('OLD_KEY'); Variable = @('DOMAINNAME', 'API_TOKEN', 'KEEP_ME'); ShowDiff = $true
            }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Output | Should -Match '\[OK\] OLD_KEY appears only as a removed line'
            $result.Output | Should -Match 'secret\.sops\.env \|'
            Assert-E2ENoLeak -Text $result.Output -Extra $script:Plaintexts

            $values = Get-E2EDecrypted
            $values.ContainsKey('OLD_KEY') | Should -BeFalse
            $values['API_TOKEN'] | Should -Be 'tok-e2e-abc123'
            $values['KEEP_ME'] | Should -Be 'keep-value-e2e'
            (Get-Content -LiteralPath $script:SecretFile -Raw) | Should -Not -Match '(?m)^OLD_KEY='
            (git -C $script:Repo diff -U0 -- secret.sops.env) -join "`n" | Should -Match '(?m)^-OLD_KEY='
        }

        It 'reports an INFO line when the removed key was never committed' {
            Invoke-E2ESops -Arguments @('set', '--value-stdin', '--input-type', 'dotenv', '--output-type', 'dotenv', $script:SecretFile, (Get-E2ENativeArgument '["FRESH_KEY"]')) -InputText '"fresh-e2e-value"' | Out-Null

            $result = Invoke-E2ESopsOp @{ Mode = 'Unset'; File = 'secret.sops.env'; Reference = $script:Reference; Remove = @('FRESH_KEY'); ShowDiff = $true }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Output | Should -Match '\[INFO\] FRESH_KEY is absent'
            (Get-E2EDecrypted).ContainsKey('FRESH_KEY') | Should -BeFalse
            Assert-E2ENoLeak -Text $result.Output -Extra ($script:Plaintexts + 'fresh-e2e-value')
        }

        It 'refuses a key that is not in the file before touching 1Password' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Unset'; File = 'secret.sops.env'; Reference = $script:Reference; Remove = @('NOT_THERE') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'NOT_THERE is not present'
            @(Get-E2EOpLog).Count | Should -Be 0
        }

        It 'uses no plaintext temp file and no editor' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Unset'; File = 'secret.sops.env'; Reference = $script:Reference; Remove = @('OLD_KEY') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Test-Path -LiteralPath $script:EditorLog | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0
        }
    }

    Context 'Generate mode' {
        It 'adds the sentinel with sops set, generates a value and keeps existing ones' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Generate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_SECRET=32') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $values = Get-E2EDecrypted
            $values['NEW_SECRET'] | Should -Match '^[0-9a-f]{64}$'
            $values['API_TOKEN'] | Should -Be 'tok-e2e-abc123'
            Assert-E2ENoLeak -Text $result.Output -Extra ($script:Plaintexts + $values['NEW_SECRET'])
            @(Get-E2EOpLog).Count | Should -Be 3 -Because 'sentinel, generate and validate each run under op'
        }

        It 'does not regenerate a variable that already has a value' {
            Invoke-E2ESopsOp @{ Mode = 'Generate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_SECRET=32') } | Out-Null
            $first = (Get-E2EDecrypted)['NEW_SECRET']

            $result = Invoke-E2ESopsOp @{ Mode = 'Generate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_SECRET=32') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            (Get-E2EDecrypted)['NEW_SECRET'] | Should -Be $first
        }
    }

    Context 'Edit mode' {
        It 'edits through the editor, re-encrypts, validates and leaves no plaintext behind' {
            $env:EDITOR_STUB_ACTION = 'append'
            $env:EDITOR_STUB_VALUE = 'edited-e2e-value'
            $env:SOPS_AGE_KEY_CMD = 'echo should-not-be-used'

            $result = Invoke-E2ESopsOp @{ Mode = 'Edit'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_KEY', 'DOMAINNAME') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $values = Get-E2EDecrypted
            $values['NEW_KEY'] | Should -Be 'edited-e2e-value'
            $values['KEEP_ME'] | Should -Be 'keep-value-e2e'
            Assert-E2ENoLeak -Text $result.Output -Extra ($script:Plaintexts + 'edited-e2e-value')

            $editorLog = @(Get-Content -LiteralPath $script:EditorLog)
            $editorLog.Count | Should -Be 1
            $editorLog[0] | Should -Match 'plaintext=yes' -Because 'the editor sees decrypted content'
            $editedPath = ($editorLog[0] -replace '^path=(.*) \| plaintext=.*$', '$1')
            Test-Path -LiteralPath $editedPath | Should -BeFalse -Because 'sops removes the plaintext temp file'
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0

            $opLog = @(Get-E2EOpLog)
            $opLog.Count | Should -Be 2
            $opLog | ForEach-Object { $_ | Should -Match 'key_cmd=unset' }
        }

        It 'pre-fills a missing -Variable as an empty line and keeps the existing keys in order' {
            $env:EDITOR_STUB_ACTION = 'fill'
            $env:EDITOR_STUB_VALUE = 'filled-e2e-value'

            $result = Invoke-E2ESopsOp @{ Mode = 'Edit'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_KEY', 'DOMAINNAME') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            (@(Get-Content -LiteralPath $script:EditorLog))[0] | Should -Match 'placeholder=yes'
            $values = Get-E2EDecrypted
            $values['NEW_KEY'] | Should -Be 'filled-e2e-value'
            $values['OLD_KEY'] | Should -Be 'old-value-e2e-xyz'
            $keys = @(Get-Content -LiteralPath $script:SecretFile | ForEach-Object { ($_ -split '=', 2)[0] } | Where-Object { $_ -notlike 'sops_*' })
            ($keys -join ',') | Should -Be 'DOMAINNAME,API_TOKEN,OLD_KEY,KEEP_ME,NEW_KEY'
            Assert-E2ENoLeak -Text $result.Output -Extra ($script:Plaintexts + 'filled-e2e-value')
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0
            @(Get-E2EOpLog).Count | Should -Be 2 -Because 'the placeholders need no extra op call'
        }

        It 'drops a placeholder that is left empty instead of saving it' {
            $env:EDITOR_STUB_ACTION = 'fill'
            $env:EDITOR_STUB_VALUE = 'filled-e2e-value'

            $result = Invoke-E2ESopsOp @{ Mode = 'Edit'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_KEY', 'LEFT_EMPTY') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'missing variable: LEFT_EMPTY'
            $values = Get-E2EDecrypted
            $values['NEW_KEY'] | Should -Be 'filled-e2e-value'
            $values.ContainsKey('LEFT_EMPTY') | Should -BeFalse
            (Get-Content -LiteralPath $script:SecretFile -Raw) | Should -Not -Match '(?m)^LEFT_EMPTY='
        }

        It 'leaves the file untouched when every placeholder stays empty' {
            $env:EDITOR_STUB_ACTION = 'none'
            $before = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($script:SecretFile))

            $result = Invoke-E2ESopsOp @{ Mode = 'Edit'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('NEW_KEY') }

            (@(Get-Content -LiteralPath $script:EditorLog))[0] | Should -Match 'placeholder=yes'
            $result.ExitCode | Should -Not -Be 0 -Because 'sops reports that the file has not changed'
            $result.Output | Should -Match 'File has not changed'
            [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($script:SecretFile)) | Should -Be $before
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0
        }

        It 'does not print the edited line when sops rejects malformed dotenv input' {
            $env:EDITOR_STUB_ACTION = 'malformed'
            $env:EDITOR_STUB_VALUE = 'leaky-e2e-plaintext'

            $result = Invoke-E2ESopsOp @{ Mode = 'Edit'; File = 'secret.sops.env'; Reference = $script:Reference }

            # sops reports the bad line, asks to re-open the editor, and the stub then repairs it.
            $result.Output | Should -Not -Match 'leaky-e2e-plaintext'
            $result.Output | Should -Match 'Press enter to return to the editor'
            $result.Output | Should -Match 'details hidden'
            Assert-E2ENoLeak -Text $result.Output -Extra ($script:Plaintexts + 'leaky-e2e-plaintext')
            $result.ExitCode | Should -Be 0 -Because $result.Output
            (Get-E2EDecrypted)['OLD_KEY'] | Should -Be 'old-value-e2e-xyz'
        }

        It 'does not retry or leave files when the editor fails' {
            $env:EDITOR_STUB_ACTION = 'fail'

            $result = Invoke-E2ESopsOp @{ Mode = 'Edit'; File = 'secret.sops.env'; Reference = $script:Reference }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match "Step 'Edit secrets with sops' failed"
            @(Get-E2EOpLog).Count | Should -Be 1
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0
            (Get-E2EDecrypted)['OLD_KEY'] | Should -Be 'old-value-e2e-xyz'
        }
    }

    Context 'Negative cases and environment handling' {
        It 'fails when the reference is not known to 1Password, without echoing it' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = 'op://other-vault/other-item/field'; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'unresolved reference'
            $result.Output | Should -Not -Match 'other-vault'
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0
        }

        It 'rejects a malformed reference before any op call' {
            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = 'not-a-reference'; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'must look like op://'
            @(Get-E2EOpLog).Count | Should -Be 0
        }

        It 'reports a missing op CLI' {
            Remove-Item -Path (Join-Path $script:Bin 'op*') -Force
            $system = if ($script:IsWin) { Join-Path $env:SystemRoot 'System32' } else { '/usr/bin' + [System.IO.Path]::PathSeparator + '/bin' }
            $env:PATH = @($script:Bin, (Split-Path $script:Tools.Git), $system, (Split-Path $script:Pwsh)) -join [System.IO.Path]::PathSeparator

            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Reference = $script:Reference; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'The 1Password CLI \(op\) was not found'
        }

        It 'uses SOPS_OP_REFERENCE when no -Reference is given' {
            $env:SOPS_OP_REFERENCE = $script:Reference

            $result = Invoke-E2ESopsOp @{ Mode = 'Validate'; File = 'secret.sops.env'; Variable = @('DOMAINNAME') }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Assert-E2ENoLeak -Text $result.Output
        }

        It 'clears SOPS_AGE_KEY_CMD for the op calls and restores the caller environment' {
            $env:SOPS_AGE_KEY_CMD = 'echo should-not-be-used'
            $env:SOPS_EDITOR = 'previous-editor'
            Import-Module $script:ModulePath -Force -DisableNameChecking
            Push-Location $script:Repo
            try {
                Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Reference $script:Reference -Variable DOMAINNAME -Force *>&1 | Out-Null
            }
            finally {
                Pop-Location
            }

            (Get-E2EOpLog) | ForEach-Object { $_ | Should -Match 'key_cmd=unset' }
            $env:SOPS_AGE_KEY_CMD | Should -Be 'echo should-not-be-used'
            $env:SOPS_EDITOR | Should -Be 'previous-editor'
            $env:SOPS_BIN | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $script:Tmp -Recurse -Force).Count | Should -Be 0 -Because 'the temp env file is removed'
        }
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCwcUhKqSlI51hj
# 3yAt95MrYHADLIRJeHWfx0d5yUer0qCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCB7i0JbmmM7GqdwobG7NZG3m8AJnW4avt/HxUwoeJFUBjANBgkqhkiG
# 9w0BAQEFAASCAgBdcyYVILf+9r7MYl1fsKV+nKNMXnNSoY/M6fEJNfZknvJzj8MR
# +P2Ubkio7kzsBbVrnjYlD9zs6LDVfc0+SjThffh8yfql9Kh9TYbp9l6niGvjMG8S
# u5ulfc1OWtix3n2PqtDUllKOkrDc5/gbp+erB+m4kThE8LrZnLGZrosdgIbq8PyR
# jQ6aF50GeA21KXIaH2ZHiscRXniZ9BPIyrR+yszOPhPrAAY1jz+VpBkG+SMMHOYO
# 2gybRfrbWgdQQ2MaabJSUuOwx9YhxL3EdWbda6d1H1P+ZH+xHNpcIRBpTM6tYMAp
# 7OX3lonOYoYymsapuRxB+Nx7KuogVY0tjw4J1YH4p1An33MZLcUzGJ2kFWVeSyH0
# qQEUCmq+S4u5D2aJZezPq5vwjO7ZtqqcgsFeNIUkJzEiY6q/E23WlsNL/WSO2X1K
# 0Ya1D00fuD14my6VWBxgNagXReA1+RSFR+5i1mQ44WTROIgKjLlqQQbA8HQ1TX9B
# DiPCm+9aWsUMDW0DYolU3OZmT4K6odub9xzKCUYImy2bGd3ooObLAW20sGscQHIE
# xByoRnK1DI+Cr/L8mxXrtOiCAIZKKp3NvmE19wNkCfZkAtjIMmrWn92Er2/p4erB
# iNO4J54DJjCrFZcHL4Y+9eMjgCZPZ8uZZf3UFGayh2+jKt8fhhrMDI2wrKGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMTYyMDIyMDdaMC8GCSqGSIb3DQEJBDEi
# BCBdZ0ZL3YXNpoNRsqkCVeqjLDpW+E7cqAyGlK24jt3wbjANBgkqhkiG9w0BAQEF
# AASCAgA1rSe4Q8su0wlzbpsUC0VkFQ0jQbuirpevFkT7/gE4Mddfjq7iCmu8j+hv
# 9jh1Cvt5dZiRbsEzzX4l77gx2+6ejW5wMMNCTIYEsQZXr2PO5hRgHfNbOQNImiz6
# atbx7L+E7tR/fo+azqjJgDNsAX0WS4es5mp16bL/6ctbqsk9cAjUtjgk6EyUa75p
# QU+3OETlBKgCf42vTuBRh/TNFBSxh+M7gPn/Z+DG177n/SJ99KjuM/5CfZDMqhuD
# acKF3zw3b1Ko+l+qnkCOOBA1D8Df8YNRb+nghDB/Iv8czpkNBrGT2t0WDj+iUShx
# 7KoKMeVLQCOl2LKDaVQsVRSYKtPfhY1HA2TwVO37eQgyjLXpt8bJGdaEKw1Y1jIo
# UseMYIP2Bjm/gOJ6lZoAXB6oT9Nnkm+sp9LSDi4SSkEi7n0zzZycwHXgHxOhS36n
# 54dbWiQN/tu5bYBuzsZNJ203tCzU63xxHJtMH/5UU2MCtY1Kp9ZCyyOVHNA16D6K
# MKfZW8tcSDKAfG/2NiLPH3RNUXrXxyO6XriyjQsUr3IfdJ19cbh1gCocw2EWEHhr
# 23l4Pkq1cTgeBQeLgDG64lm9IIglmCgjZDOQkWURYcGXSWlcjEKr/mlT9st7jr41
# rUrgmUW4bBcX1ScwjjJEet/zsRSPnqi0jMttPnscxH9/5f+bKg==
# SIG # End signature block
