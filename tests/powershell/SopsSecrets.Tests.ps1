#Requires -Version 5.1
<#
.SYNOPSIS
    Pester tests for Invoke-SopsOp (SOPS editing through 1Password).

.DESCRIPTION
    Every native call (op, mise, sops, Git Bash) goes through Invoke-SopsOpNative,
    which is mocked here, so no 1Password, sops or Git Bash is needed. The
    reference used below is a fake placeholder.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $modulePath = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers"
    Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force -DisableNameChecking

    $script:ArtifactsRoot = Join-Path $script:RepoRoot ".test-artifacts"
    $script:TestDir = New-Item -ItemType Directory -Path (Join-Path $script:ArtifactsRoot "sops-tests-$(Get-Random)") -Force
}

AfterAll {
    if (Test-Path $script:TestDir) {
        Remove-Item -Recurse -Force $script:TestDir.FullName -ErrorAction SilentlyContinue
    }
    if ((Test-Path $script:ArtifactsRoot) -and -not (Get-ChildItem -LiteralPath $script:ArtifactsRoot -Force -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $script:ArtifactsRoot -Force -ErrorAction SilentlyContinue
    }
}

Describe "Invoke-SopsOp Function" -Tag "Unit" {
    BeforeEach {
        $script:repo = New-Item -ItemType Directory -Path (Join-Path $script:TestDir.FullName "repo-$(Get-Random)") -Force
        New-Item -ItemType Directory -Path (Join-Path $script:repo.FullName 'scripts') -Force | Out-Null
        foreach ($name in 'validate-sops-secrets.sh', 'generate-sops-secrets.sh') {
            Set-Content -LiteralPath (Join-Path $script:repo.FullName "scripts/$name") -Value '#!/bin/bash'
        }
        Set-Content -LiteralPath (Join-Path $script:repo.FullName 'secret.sops.env') -Value @(
            'EXISTING=ENC[AES256_GCM,data:abc]'
            'OLD_KEY=ENC[AES256_GCM,data:def]'
            'sops_version=3.9.0'
        )
        $script:ref = 'op://fake-vault/fake-item/fake-field'
        $script:savedBin = $env:SOPS_BIN
        $script:savedEditor = $env:SOPS_EDITOR
        $script:savedRefs = @(Get-ChildItem -Path Env: | Where-Object { $_.Value -match '^\s*op://' } | ForEach-Object { , @($_.Name, $_.Value) })
        $script:savedOther = @{ SOPS_OP_REFERENCE = $env:SOPS_OP_REFERENCE; OTHER_TOKEN = $env:OTHER_TOKEN; SOPS_AGE_KEY_CMD = $env:SOPS_AGE_KEY_CMD }
        $env:SOPS_EDITOR = 'previous-editor'
        Remove-Item Env:SOPS_BIN -ErrorAction SilentlyContinue
        foreach ($saved in $script:savedRefs) { Remove-Item -LiteralPath "Env:$($saved[0])" -ErrorAction SilentlyContinue }
    }

    AfterEach {
        $env:SOPS_BIN = $script:savedBin
        $env:SOPS_EDITOR = $script:savedEditor
        if ($null -eq $script:savedBin) { Remove-Item Env:SOPS_BIN -ErrorAction SilentlyContinue }
        if ($null -eq $script:savedEditor) { Remove-Item Env:SOPS_EDITOR -ErrorAction SilentlyContinue }
        foreach ($name in $script:savedOther.Keys) {
            if ($null -eq $script:savedOther[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
            else { Set-Item -LiteralPath "Env:$name" -Value $script:savedOther[$name] }
        }
        foreach ($saved in $script:savedRefs) { Set-Item -LiteralPath "Env:$($saved[0])" -Value $saved[1] }
        Remove-Item -Recurse -Force $script:repo.FullName -ErrorAction SilentlyContinue
    }

    Context "Native redaction" {
        It "Should hide a multiline pasted value in real native stderr and keep the exit code" {
            InModuleScope DotfilesHelpers {
                $script = '[Console]::Error.WriteLine("Input string LEAKA"); [Console]::Error.WriteLine("LEAKB"); [Console]::Error.WriteLine("LEAKC does not match sops'' data format"); exit 3'
                $pwshExe = (Get-Process -Id $PID).Path
                $script:Cap = @()
                Mock Out-Host { $script:Cap += "$InputObject" }
                $script:r = Invoke-SopsOpNative -FilePath $pwshExe -ArgumentList @('-NoProfile', '-Command', $script) -RedactOutput
                ($script:Cap -join "`n") | Should -Not -Match 'LEAK'
                $script:Cap.Count | Should -BeGreaterThan 0
                $script:r.ExitCode | Should -Be 3
            }
        }
    }

    Context "Normal runs" {
        BeforeEach {
            InModuleScope DotfilesHelpers {
                $script:Calls = [System.Collections.ArrayList]::new()
                Mock Get-Command { [pscustomobject]@{ Name = 'op' } } -ParameterFilter { $Name -eq 'op' }
                Mock Get-SopsGitBashPath { 'C:\Program Files\Git\bin\bash.exe' }
                Mock Get-SopsOpConfirmation { $true }
                Mock Write-Host { }
                Mock Write-Warning { }
                Mock Invoke-SopsOpNative {
                    if ($FilePath -eq 'mise') {
                        return [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\mise\sops.exe' }
                    }
                    $envArg = $ArgumentList | Where-Object { $_ -like '--env-file=*' }
                    [void]$script:Calls.Add([pscustomobject]@{
                            Args        = $ArgumentList
                            InputText   = $InputText
                            EnvFile     = ($envArg -replace '^--env-file=', '')
                            EnvContent  = (Get-Content -LiteralPath ($envArg -replace '^--env-file=', '') -Raw)
                            SopsBin     = $env:SOPS_BIN
                            SopsEditor  = $env:SOPS_EDITOR
                        })
                    return [pscustomobject]@{ ExitCode = 0; Output = $null }
                }
            }
        }

        It "Should run sops edit then the validator under op run with the reference in a temp env file" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'DB_PASSWORD' -Reference $Ref -RepoRoot $Repo -Force

                $script:Calls.Count | Should -Be 2
                $script:Calls[0].Args | Should -Contain 'edit'
                $script:Calls[0].Args | Should -Contain 'dotenv'
                $script:Calls[0].Args | Should -Contain 'secret.sops.env'
                $script:Calls[0].Args[0] | Should -Be 'run'
                $script:Calls[0].Args[2] | Should -Be '--'
                $script:Calls[0].EnvContent | Should -Be "SOPS_AGE_KEY=`"$Ref`"`n"
                $script:Calls[0].SopsBin | Should -Be 'C:/tools/mise/sops.exe'
                $script:Calls[0].SopsEditor | Should -Match ' DB_PASSWORD code --wait$' -Because 'DB_PASSWORD is not in the file yet'
                $script:Calls[1].Args | Should -Contain 'scripts/validate-sops-secrets.sh'
                $script:Calls[1].Args | Should -Contain 'DB_PASSWORD'
            }
        }

        It "Should clean up the temp env file and restore environment variables" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'DB_PASSWORD' -Reference $Ref -RepoRoot $Repo -Force

                Test-Path -LiteralPath $script:Calls[0].EnvFile | Should -BeFalse
                $env:SOPS_BIN | Should -BeNullOrEmpty
                $env:SOPS_EDITOR | Should -Be 'previous-editor'
            }
        }

        It "Should use SOPS_OP_REFERENCE when -Reference is omitted and add the op:// scheme" {
            $env:SOPS_OP_REFERENCE = 'fake-vault/fake-item/fake-field'
            try {
                InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                    param($Repo, $Ref)
                    Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A' -RepoRoot $Repo -Force
                    $script:Calls[0].EnvContent | Should -Be "SOPS_AGE_KEY=`"$Ref`"`n"
                }
            }
            finally {
                Remove-Item Env:SOPS_OP_REFERENCE -ErrorAction SilentlyContinue
            }
        }

        It "Should still accept a full op:// value in SOPS_OP_REFERENCE" {
            $env:SOPS_OP_REFERENCE = $script:ref
            try {
                InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                    param($Repo, $Ref)
                    Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A' -RepoRoot $Repo -Force
                    $script:Calls[0].EnvContent | Should -Be "SOPS_AGE_KEY=`"$Ref`"`n"
                }
            }
            finally {
                Remove-Item Env:SOPS_OP_REFERENCE -ErrorAction SilentlyContinue
            }
        }

        It "Should let -Reference override a saved default, hide the default from op and restore it" {
            $env:SOPS_OP_REFERENCE = 'saved-vault/saved-item/saved-field'
            try {
                InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                    param($Repo, $Ref)
                    $script:SeenDefault = 'unset'
                    Mock Invoke-SopsOpNative {
                        if ($FilePath -eq 'mise') { return [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\mise\sops.exe' } }
                        $script:SeenDefault = $env:SOPS_OP_REFERENCE
                        [pscustomobject]@{ ExitCode = 0; Output = $null }
                    }
                    Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force
                    $script:SeenDefault | Should -BeNullOrEmpty
                    $script:Calls.Count | Should -Be 0
                }
                $env:SOPS_OP_REFERENCE | Should -Be 'saved-vault/saved-item/saved-field'
            }
            finally {
                Remove-Item Env:SOPS_OP_REFERENCE -ErrorAction SilentlyContinue
            }
        }

        It "Should fail with an actionable message when no reference is configured" {
            $saved = $env:SOPS_OP_REFERENCE
            Remove-Item Env:SOPS_OP_REFERENCE -ErrorAction SilentlyContinue
            try {
                InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName } {
                    param($Repo)
                    $err = $null
                    try { Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A' -RepoRoot $Repo -Force }
                    catch { $err = $_.Exception.Message }
                    $err | Should -Match 'chezmoi init --prompt'
                    $err | Should -Match 'SetEnvironmentVariable\(''SOPS_OP_REFERENCE''.*<vault>/<item>/<field>'
                    $err | Should -Match '-Reference'
                    $script:Calls.Count | Should -Be 0
                }
            }
            finally {
                if ($null -ne $saved) { $env:SOPS_OP_REFERENCE = $saved }
            }
        }

        It "Should never print the reference" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force
                Should -Not -Invoke Write-Host -ParameterFilter { "$Object" -like '*fake-vault*' -or "$Object" -like '*op://*' }
            }
        }

        It "Should print the disclosure before accessing 1Password and honor a declined prompt" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Mock Get-SopsOpConfirmation { $false }
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo

                Should -Invoke Write-Host -ParameterFilter { "$Object" -like '*1Password access disclosure*' }
                Should -Invoke Get-SopsOpConfirmation -Times 1 -Exactly
                $script:Calls.Count | Should -Be 0
            }
        }

        It "Should print a static Local History reminder in Edit mode without reading VS Code settings" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Reference $Ref -RepoRoot $Repo -Force
                Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*Local History*secret.sops.env*' }
                Should -Not -Invoke Write-Warning
            }
        }

        It "Should name the actual file in the Local History reminder" {
            Copy-Item -LiteralPath (Join-Path $script:repo.FullName 'secret.sops.env') -Destination (Join-Path $script:repo.FullName 'custom.enc.env')
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'custom.enc.env' -Reference $Ref -RepoRoot $Repo -Force
                Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*Local History*custom.enc.env*' }
            }
        }

        It "Should redact the output of every sops step because it can quote plaintext" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                $script:Redacted = @()
                Mock Invoke-SopsOpNative {
                    if ($FilePath -eq 'mise') { return [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\mise\sops.exe' } }
                    $script:Redacted += [bool]$RedactOutput
                    [pscustomobject]@{ ExitCode = 0; Output = $null }
                }
                Invoke-SopsOp -Mode Generate -File 'secret.sops.env' -Variable 'EXISTING=32', 'NEW_ONE=32' -Reference $Ref -RepoRoot $Repo -Force
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force
                $script:Redacted.Count | Should -Be 5
                ($script:Redacted | Where-Object { -not $_ }).Count | Should -Be 0
            }
        }

        It "Should hide quoted plaintext in sops parse-error lines" {
            InModuleScope DotfilesHelpers {
                $line = 'level=error msg="Press enter to return to the editor, or Ctrl+C to exit." error="invalid dotenv input line: bad LEAKYVALUE\r"'
                $redacted = ConvertTo-SopsRedactedLine -Line $line
                $redacted | Should -Not -Match 'LEAKYVALUE'
                $redacted | Should -Match 'Press enter to return to the editor'
                (ConvertTo-SopsRedactedLine -Line 'invalid dotenv input line: bad LEAKYVALUE') | Should -Not -Match 'LEAKYVALUE'
                (ConvertTo-SopsRedactedLine -Line 'plain progress line') | Should -Be 'plain progress line'
            }
        }

        It "Should hide pasted values and op references in diagnostics" {
            InModuleScope DotfilesHelpers {
                $m = ConvertTo-SopsRedactedLine -Line "Input string pasted-LEAKYVALUE does not match sops' data format"
                $m | Should -Not -Match 'LEAKYVALUE'
                $m | Should -Match 'does not match'
                $multi = "Input string line-one`nLEAKYVALUE2`nrest does not match sops' data format"
                (ConvertTo-SopsRedactedLine -Line $multi) | Should -Not -Match 'LEAKYVALUE2'
                $op = ConvertTo-SopsRedactedLine -Line '[ERROR] could not read secret op://FakeVault/FakeItem/field: not found'
                $op | Should -Not -Match 'FakeVault|FakeItem'
                $op | Should -Match 'not found'
            }
        }

        It "Should hide a multiline pasted value across records and in the native path" {
            InModuleScope DotfilesHelpers {
                $state = @{ Hiding = $false }
                $out = @("Input string LEAKA", 'LEAKB', "LEAKC does not match sops' data format", 'next line') |
                    ForEach-Object { ConvertTo-SopsRedactedLine -Line $_ -State $state }
                ($out -join "`n") | Should -Not -Match 'LEAK'
                $out | Should -Contain 'next line'

                $state = @{ Hiding = $false }
                $out = @('Input string LEAKA', 'level=error LEAKB', 'time=now LEAKC', 'Press enter to return to the editor, or Ctrl+C to exit. LEAKD', "LEAKE does not match sops' data format", 'after') |
                    ForEach-Object { ConvertTo-SopsRedactedLine -Line $_ -State $state }
                ($out -join "`n") | Should -Not -Match 'LEAK'
                ($out -join "`n") | Should -Match 'Press enter'
                $out | Should -Contain 'after'
            }
        }

        It "Should skip the prompt with -Force" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force
                Should -Invoke Get-SopsOpConfirmation -Times 0 -Exactly
            }
        }

        It "Should match Generate sentinel names case-sensitively" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -Mode Generate -File 'secret.sops.env' -Variable 'existing=32' -Reference $Ref -RepoRoot $Repo -Force
                $sets = @($script:Calls | Where-Object { $_.Args -contains 'set' })
                $sets.Count | Should -Be 1
                $sets[0].Args | Should -Contain '["existing"]'
            }
        }

        It "Should only add sentinels for variables that are missing in Generate mode" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -Mode Generate -File 'secret.sops.env' -Variable 'EXISTING=32', 'NEW_ONE=32' -Reference $Ref -RepoRoot $Repo -Force

                $sets = @($script:Calls | Where-Object { $_.Args -contains 'set' })
                $sets.Count | Should -Be 1
                $sets[0].Args | Should -Contain '["NEW_ONE"]'
                $sets[0].InputText | Should -Be '"GENERATE"'
                $script:Calls.Count | Should -Be 3
                $script:Calls[1].Args | Should -Contain 'scripts/generate-sops-secrets.sh'
                $script:Calls[1].Args | Should -Contain 'EXISTING=32'
                $script:Calls[2].Args | Should -Contain 'scripts/validate-sops-secrets.sh'
                $script:Calls[2].Args | Should -Contain 'EXISTING'
                $script:Calls[2].Args | Should -Not -Contain 'EXISTING=32'
            }
        }

        It "Should run only the validator in Validate mode" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A', 'B' -Reference $Ref -RepoRoot $Repo -Force
                $script:Calls.Count | Should -Be 1
                $script:Calls[0].Args | Should -Contain 'scripts/validate-sops-secrets.sh'
            }
        }

        It "Should route Edit mode through the placeholder hook for missing -Variable keys only" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'EXISTING', 'NEW_A', 'NEW_B', 'NEW_A' -Reference $Ref -RepoRoot $Repo -Force

                $script:Calls.Count | Should -Be 2 -Because 'the placeholders need no extra op call'
                $editor = $script:Calls[0].SopsEditor
                $editor | Should -Match "-File '[^']*Invoke-SopsPlaceholderEditor\.ps1' NEW_A,NEW_B code --wait$"
                $editor | Should -Match "^'[^']+' -NoLogo -NoProfile -NonInteractive "
                $hook = [regex]::Match($editor, "-File '([^']+)'").Groups[1].Value
                Test-Path -LiteralPath $hook | Should -BeTrue
                $script:Calls[1].Args | Should -Contain 'NEW_A'
                Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*Not yet in the file: NEW_A, NEW_B*' }
                $env:SOPS_EDITOR | Should -Be 'previous-editor'
            }
        }

        It "Should keep the plain editor when every -Variable key is already present" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'EXISTING', 'OLD_KEY' -Reference $Ref -RepoRoot $Repo -Force
                $script:Calls[0].SopsEditor | Should -Be 'code --wait'
                Should -Not -Invoke Write-Host -ParameterFilter { "$Object" -like '*Not yet in the file*' }
            }
        }

        It "Should match existing keys case-sensitively when choosing placeholders" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -File 'secret.sops.env' -Variable 'existing' -Reference $Ref -RepoRoot $Repo -Force
                $script:Calls[0].SopsEditor | Should -Match ' existing code --wait$'
            }
        }

        It "Should fail clearly for a file that does not exist, without creating it" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                { Invoke-SopsOp -File 'new.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force } |
                    Should -Throw '*File not found: new.sops.env*does not create new secret files*sops edit new.sops.env*'
                Test-Path -LiteralPath (Join-Path $Repo 'new.sops.env') | Should -BeFalse
                $script:Calls.Count | Should -Be 0
            }
        }
    }

    Context "Placeholder editor hook" {
        BeforeAll {
            $script:Hook = Join-Path $script:RepoRoot 'home/dot_config/powershell/modules/DotfilesHelpers/Scripts/Invoke-SopsPlaceholderEditor.ps1'
            $script:PwshExe = (Get-Process -Id $PID).Path
        }

        BeforeEach {
            # Stub editor: logs what it saw and applies $env:HOOK_STUB_FILL (NAME=value) to an empty NAME= line.
            $script:Stub = Join-Path $script:repo.FullName 'editor-stub.ps1'
            $script:StubLog = Join-Path $script:repo.FullName 'editor-stub.log'
            Set-Content -LiteralPath $script:Stub -Value @(
                '$path = $args[-1]'
                '$text = [System.IO.File]::ReadAllText($path)'
                '[System.IO.File]::WriteAllText($env:HOOK_STUB_LOG, $text.Replace("`r", "\r").Replace("`n", "\n"))'
                'if ($env:HOOK_STUB_FILL) {'
                '    $name = $env:HOOK_STUB_FILL.Split("=")[0]'
                '    $text = $text -creplace "(?m)^$name=(?=\r?(\n|\z))", $env:HOOK_STUB_FILL'
                '    [System.IO.File]::WriteAllText($path, $text)'
                '}'
                'if ($env:HOOK_STUB_CLEAR) {'
                '    $text = $text -creplace "(?m)^$($env:HOOK_STUB_CLEAR)=[^\r\n]*", "$($env:HOOK_STUB_CLEAR)="'
                '    [System.IO.File]::WriteAllText($path, $text)'
                '}'
                'exit ([int]$env:HOOK_STUB_EXIT)'
            )
            $script:Target = Join-Path $script:repo.FullName 'plain.env'
            $env:HOOK_STUB_LOG = $script:StubLog
            $env:HOOK_STUB_FILL = ''
            $env:HOOK_STUB_CLEAR = ''
            $env:HOOK_STUB_EXIT = '0'
        }

        AfterEach {
            Remove-Item Env:HOOK_STUB_LOG, Env:HOOK_STUB_FILL, Env:HOOK_STUB_CLEAR, Env:HOOK_STUB_EXIT -ErrorAction SilentlyContinue
        }

        It "Should drop a key cleared again when sops reopens the editor after a parse error" {
            [System.IO.File]::WriteAllText($script:Target, "A=1`n")

            # First editor run: the user fills NEW_A; sops then rejects another line and reopens the same file.
            $env:HOOK_STUB_FILL = 'NEW_A=filled'
            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'NEW_A' $script:PwshExe -NoProfile -File $script:Stub $script:Target
            [System.IO.File]::ReadAllText($script:Target) | Should -BeExactly "A=1`nNEW_A=filled`n"

            # Second run: NEW_A is already in the buffer, so it is not added again, but the user clears it.
            $env:HOOK_STUB_FILL = ''
            $env:HOOK_STUB_CLEAR = 'NEW_A'
            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'NEW_A' $script:PwshExe -NoProfile -File $script:Stub $script:Target
            $LASTEXITCODE | Should -Be 0
            Get-Content -LiteralPath $script:StubLog -Raw | Should -Be 'A=1\nNEW_A=filled\n'
            [System.IO.File]::ReadAllText($script:Target) | Should -BeExactly "A=1`n"
        }

        It "Should show missing keys as empty lines, keep a filled one and drop the empty one" {
            [System.IO.File]::WriteAllText($script:Target, "# note`nA=1`nB=2`n")
            $env:HOOK_STUB_FILL = 'NEW_A=filled'

            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'NEW_A,A,NEW_B' $script:PwshExe -NoProfile -File $script:Stub $script:Target
            $LASTEXITCODE | Should -Be 0

            Get-Content -LiteralPath $script:StubLog -Raw | Should -Be '# note\nA=1\nB=2\nNEW_A=\nNEW_B=\n'
            [System.IO.File]::ReadAllText($script:Target) | Should -BeExactly "# note`nA=1`nB=2`nNEW_A=filled`n"
        }

        It "Should restore the exact original when nothing is filled in" {
            [System.IO.File]::WriteAllText($script:Target, "A=1`r`nB=2")

            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'NEW_A' $script:PwshExe -NoProfile -File $script:Stub $script:Target
            $LASTEXITCODE | Should -Be 0

            Get-Content -LiteralPath $script:StubLog -Raw | Should -Be 'A=1\r\nB=2\r\nNEW_A=\r\n'
            [System.IO.File]::ReadAllText($script:Target) | Should -BeExactly "A=1`r`nB=2"
        }

        It "Should pass the editor's exit code through and still remove the placeholders" {
            [System.IO.File]::WriteAllText($script:Target, "A=1`n")
            $env:HOOK_STUB_EXIT = '7'

            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'NEW_A' $script:PwshExe -NoProfile -File $script:Stub $script:Target
            $LASTEXITCODE | Should -Be 7
            [System.IO.File]::ReadAllText($script:Target) | Should -BeExactly "A=1`n"
        }

        It "Should add nothing when every key is present and pass editor options through" {
            [System.IO.File]::WriteAllText($script:Target, "A=1`n")

            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'A' $script:PwshExe -NoProfile -File $script:Stub --wait $script:Target
            $LASTEXITCODE | Should -Be 0
            Get-Content -LiteralPath $script:StubLog -Raw | Should -Be 'A=1\n'
        }

        It "Should refuse an invalid key name without touching the file" {
            [System.IO.File]::WriteAllText($script:Target, "A=1`n")

            & $script:PwshExe -NoProfile -NonInteractive -File $script:Hook 'BAD-NAME' $script:PwshExe -NoProfile -File $script:Stub $script:Target 2>$null
            $LASTEXITCODE | Should -Be 2
            Test-Path -LiteralPath $script:StubLog | Should -BeFalse
            [System.IO.File]::ReadAllText($script:Target) | Should -BeExactly "A=1`n"
        }
    }

    Context "Unset mode" {
        BeforeEach {
            $env:SOPS_AGE_KEY_CMD = 'previous-key-cmd'
            InModuleScope DotfilesHelpers {
                $script:Calls = [System.Collections.ArrayList]::new()
                $script:GitDiff = @('-OLD_KEY=ENC[AES256_GCM,data:def]')
                Mock Get-Command { [pscustomobject]@{ Name = 'op' } } -ParameterFilter { $Name -eq 'op' }
                Mock Get-SopsGitBashPath { 'C:\Program Files\Git\bin\bash.exe' }
                Mock Get-SopsOpConfirmation { $true }
                Mock Write-Host { }
                Mock Write-Warning { }
                Mock Invoke-SopsOpNative {
                    if ($FilePath -eq 'mise') {
                        return [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\mise\sops.exe' }
                    }
                    if ($FilePath -eq 'git') {
                        [void]$script:Calls.Add([pscustomobject]@{ Git = $ArgumentList })
                        return [pscustomobject]@{ ExitCode = 0; Output = $(if ($Capture) { $script:GitDiff }) }
                    }
                    $envArg = $ArgumentList | Where-Object { $_ -like '--env-file=*' }
                    [void]$script:Calls.Add([pscustomobject]@{
                            Args       = $ArgumentList
                            EnvFile    = ($envArg -replace '^--env-file=', '')
                            EnvContent = (Get-Content -LiteralPath ($envArg -replace '^--env-file=', '') -Raw)
                            KeyCmd     = $env:SOPS_AGE_KEY_CMD
                        })
                    if ($ArgumentList -contains 'unset') {
                        $key = ($ArgumentList[-1] -replace '[\[\]"]', '')
                        $path = $ArgumentList[-2]
                        $kept = @(Get-Content -LiteralPath $path | Where-Object { $_ -notmatch "^$key=" })
                        Set-Content -LiteralPath $path -Value $kept
                    }
                    return [pscustomobject]@{ ExitCode = 0; Output = $null }
                }
            }
        }

        AfterEach {
            Remove-Item Env:SOPS_AGE_KEY_CMD -ErrorAction SilentlyContinue
        }

        It "Should unset each key under op run, validate, and run the diff check" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY' -Variable 'EXISTING' -ShowDiff -Reference $Ref -RepoRoot $Repo -Force

                $unset = @($script:Calls | Where-Object { $_.Args -contains 'unset' })
                $unset.Count | Should -Be 1
                $unset[0].Args[0] | Should -Be 'run'
                $unset[0].Args | Should -Contain '["OLD_KEY"]'
                $unset[0].Args | Should -Contain 'dotenv'
                $unset[0].EnvContent | Should -Be "SOPS_AGE_KEY=`"$Ref`"`n"
                $unset[0].KeyCmd | Should -BeNullOrEmpty
                @($script:Calls | Where-Object { $_.Args -contains 'edit' }).Count | Should -Be 0
                @($script:Calls | Where-Object { $_.Args -contains 'scripts/validate-sops-secrets.sh' }).Count | Should -Be 1
                $git = @($script:Calls | Where-Object { $_.Git })
                $git.Count | Should -Be 2
                $git[0].Git | Should -Contain '--stat'
                Should -Not -Invoke Write-Host -ParameterFilter { "$Object" -match 'op://|ENC\[|fake-vault' }
            }
        }

        It "Should clean up the temp env file and restore SOPS_AGE_KEY_CMD" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY' -Reference $Ref -RepoRoot $Repo -Force
                Test-Path -LiteralPath $script:Calls[0].EnvFile | Should -BeFalse
                $env:SOPS_AGE_KEY_CMD | Should -Be 'previous-key-cmd'
                $env:SOPS_BIN | Should -BeNullOrEmpty
            }
        }

        It "Should skip validation and the diff check when not requested" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY' -Reference $Ref -RepoRoot $Repo -Force
                $script:Calls.Count | Should -Be 1
            }
        }

        It "Should fail the check when the removed key shows up as an added line" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                $script:GitDiff = @('-OLD_KEY=ENC[AES256_GCM,data:def]', '+OLD_KEY=ENC[AES256_GCM,data:new]')
                { Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY' -ShowDiff -Reference $Ref -RepoRoot $Repo -Force } |
                    Should -Throw '*removed-key check failed*'
            }
        }

        It "Should not throw when the key had no removed line because it was never committed" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                $script:GitDiff = @()
                { Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY' -ShowDiff -Reference $Ref -RepoRoot $Repo -Force } |
                    Should -Not -Throw
            }
        }

        It "Should compare key names case-sensitively and remove a repeated name only once" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Add-Content -LiteralPath (Join-Path $Repo 'secret.sops.env') -Value 'old_key=ENC[AES256_GCM,data:low]'
                $script:GitDiff = @('-OLD_KEY=ENC[AES256_GCM,data:def]')
                Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY', 'OLD_KEY' -Variable 'old_key' -ShowDiff -Reference $Ref -RepoRoot $Repo -Force

                @($script:Calls | Where-Object { $_.Args -contains 'unset' }).Count | Should -Be 1
                $git = @($script:Calls | Where-Object { $_.Git })
                $git[0].Git | Should -Contain '--no-textconv'
                $git[0].Git | Should -Contain '--no-ext-diff'
                $git[1].Git | Should -Contain '--no-textconv'
            }
        }

        It "Should reject a key that is not in the file, a missing -Remove, and overlapping lists" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                { Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'NOPE' -Reference $Ref -RepoRoot $Repo -Force } | Should -Throw '*not present*'
                { Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Reference $Ref -RepoRoot $Repo -Force } | Should -Throw '*-Remove is required*'
                { Invoke-SopsOp -Mode Unset -File 'secret.sops.env' -Remove 'OLD_KEY' -Variable 'OLD_KEY' -Reference $Ref -RepoRoot $Repo -Force } | Should -Throw '*both -Remove and -Variable*'
                { Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A' -Remove 'OLD_KEY' -Reference $Ref -RepoRoot $Repo -Force } | Should -Throw '*only be used with -Mode Unset*'
                $script:Calls.Count | Should -Be 0
            }
        }
    }

    Context "Failures" {
        BeforeEach {
            InModuleScope DotfilesHelpers {
                $script:Calls = [System.Collections.ArrayList]::new()
                Mock Get-Command { [pscustomobject]@{ Name = 'op' } } -ParameterFilter { $Name -eq 'op' }
                Mock Get-SopsGitBashPath { 'C:\Program Files\Git\bin\bash.exe' }
                Mock Get-SopsOpConfirmation { $true }
                Mock Write-Host { }
                Mock Write-Warning { }
            }
        }

        It "Should not retry a failed step and should still clean up" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Mock Invoke-SopsOpNative {
                    if ($FilePath -eq 'mise') {
                        return [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\sops.exe' }
                    }
                    $envArg = $ArgumentList | Where-Object { $_ -like '--env-file=*' }
                    [void]$script:Calls.Add(($envArg -replace '^--env-file=', ''))
                    return [pscustomobject]@{ ExitCode = 1; Output = $null }
                }

                { Invoke-SopsOp -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force } |
                    Should -Throw '*failed with exit code 1*Not retrying*'

                $script:Calls.Count | Should -Be 1
                Test-Path -LiteralPath $script:Calls[0] | Should -BeFalse
                $env:SOPS_BIN | Should -BeNullOrEmpty
                $env:SOPS_EDITOR | Should -Be 'previous-editor'
            }
        }

        It "Should reject a malformed reference without echoing it" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName } {
                param($Repo)
                Mock Invoke-SopsOpNative { [pscustomobject]@{ ExitCode = 0; Output = 'x' } }
                $bad = 'not-a-reference-secret-text'
                $caught = $null
                try { Invoke-SopsOp -File 'secret.sops.env' -Reference $bad -RepoRoot $Repo -Force } catch { $caught = $_ }
                $caught | Should -Not -BeNullOrEmpty
                $caught.Exception.Message | Should -Not -Match 'secret-text'
                Should -Invoke Invoke-SopsOpNative -Times 0 -Exactly
            }
        }

        It "Should reject other inherited op:// variables without echoing their values" {
            $env:OTHER_TOKEN = 'op://other-vault/other-item/other-secret'
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Mock Get-Command { [pscustomobject]@{ Name = 'op' } } -ParameterFilter { $Name -eq 'op' }
                Mock Invoke-SopsOpNative { [pscustomobject]@{ ExitCode = 0; Output = 'x' } }
                $caught = $null
                try { Invoke-SopsOp -File 'secret.sops.env' -Reference $Ref -RepoRoot $Repo -Force } catch { $caught = $_ }
                $caught | Should -Not -BeNullOrEmpty
                $caught.Exception.Message | Should -Match 'OTHER_TOKEN'
                $caught.Exception.Message | Should -Not -Match 'other-secret'
                Should -Invoke Invoke-SopsOpNative -Times 0 -Exactly
            }
        }

        It "Should allow SOPS_OP_REFERENCE when it is the reference in use" {
            $env:SOPS_OP_REFERENCE = $script:ref
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName } {
                param($Repo)
                Mock Get-Command { [pscustomobject]@{ Name = 'op' } } -ParameterFilter { $Name -eq 'op' }
                Mock Get-SopsGitBashPath { 'C:\Program Files\Git\bin\bash.exe' }
                Mock Write-Host { }
                Mock Write-Warning { }
                Mock Invoke-SopsOpNative { [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\sops.exe' } }
                { Invoke-SopsOp -File 'secret.sops.env' -RepoRoot $Repo -Force } | Should -Not -Throw
            }
        }

        It "Should resolve sops from the repository root" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                $script:MiseDir = $null
                Mock Write-Warning { }
                Mock Get-Command { [pscustomobject]@{ Name = 'op' } } -ParameterFilter { $Name -eq 'op' }
                Mock Get-SopsGitBashPath { 'C:\Program Files\Git\bin\bash.exe' }
                Mock Write-Host { }
                Mock Invoke-SopsOpNative {
                    if ($FilePath -eq 'mise') { $script:MiseDir = (Get-Location).ProviderPath }
                    [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\sops.exe' }
                }
                Invoke-SopsOp -File 'secret.sops.env' -Reference $Ref -RepoRoot $Repo -Force
                $script:MiseDir | Should -Be (Resolve-Path -LiteralPath $Repo).ProviderPath
            }
        }

        It "Should refuse a file that is not SOPS-encrypted" {
            Set-Content -LiteralPath (Join-Path $script:repo.FullName 'plain.env') -Value 'A=1'
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Mock Invoke-SopsOpNative { [pscustomobject]@{ ExitCode = 0; Output = 'x' } }
                { Invoke-SopsOp -File 'plain.env' -Reference $Ref -RepoRoot $Repo -Force } | Should -Throw '*SOPS-encrypted*'
                Should -Invoke Invoke-SopsOpNative -Times 0 -Exactly
            }
        }

        It "Should require Git Bash when scripts are needed" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                Mock Get-SopsGitBashPath { $null }
                Mock Invoke-SopsOpNative { [pscustomobject]@{ ExitCode = 0; Output = 'C:\tools\sops.exe' } }
                { Invoke-SopsOp -Mode Validate -File 'secret.sops.env' -Variable 'A' -Reference $Ref -RepoRoot $Repo -Force } |
                    Should -Throw '*Git Bash*'
            }
        }

        It "Should reject Generate specs outside 16-1024 bytes" {
            InModuleScope DotfilesHelpers -Parameters @{ Repo = $script:repo.FullName; Ref = $script:ref } {
                param($Repo, $Ref)
                { Invoke-SopsOp -Mode Generate -File 'secret.sops.env' -Variable 'A=8' -Reference $Ref -RepoRoot $Repo -Force } |
                    Should -Throw '*NAME=BYTES*'
            }
        }
    }

    Context "Native argument quoting" {
        It "Should deliver embedded double quotes to the native process" {
            $script = Join-Path $script:repo.FullName 'echo-arg.ps1'
            Set-Content -LiteralPath $script -Value 'param($v) [Console]::Out.Write($v)'
            $pwshPath = (Get-Process -Id $PID).Path
            $result = InModuleScope DotfilesHelpers -Parameters @{ Pwsh = $pwshPath; Script = $script } {
                param($Pwsh, $Script)
                Invoke-SopsOpNative -FilePath $Pwsh -ArgumentList @('-NoProfile', '-File', $Script, '["NAME"]') -Capture
            }
            (@($result.Output) -join '') | Should -Be '["NAME"]'
        }
    }

    Context "Source hygiene" {
        It "Should contain only ASCII" {
            $path = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers/Public/SopsSecrets.ps1"
            (Get-Content -LiteralPath $path -Raw) | Should -Not -Match '[^\x00-\x7F]'
        }
    }
}
