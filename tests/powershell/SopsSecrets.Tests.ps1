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

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCyWaD0brAosOF8
# 57MzmAxq653uKdLrdIRR3tsHIhnZzaCCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCDHq+QXU+oj2MRhYI+0Ix8yb6SQu3+tbYJXu6kZ6AWMPjANBgkqhkiG
# 9w0BAQEFAASCAgC362Cg4SGHzk1K3KDQAxQRLYrsu9RvLUZCRJjEt7Lh+enT5thw
# 0Ac7/GXrU5mB2ewOaVim0Xr7fiLK88M1E4A4QGTSEmlKoKfpKqZnhPObgv/Ex38U
# +UPYU826vfv/GFHQMsKJajnkk8mgoAxyf9hA++oblxsSiGFSWrlMfTpFzGETHJqN
# xtFLMRCS+kIABOAruWuHsFlUkogJAb5wSm7uvzLSlgp9lcb4BQwGlCvR/JGXo5eW
# /mG4Q/lo9KkTDn7iWm3gUWwe1UpuMA12l4VqYmQWbcWJaFm1QuM0HubmImCvFmX6
# R9JzO9N1KZVuV/JxMD5JeNF49+qyGypRxVBhJEYkZSJBayNKP6lGdZZBSz7ETI+g
# VKs31PUVmlHknIO+qwhTC1ad3ntBNLpxrfWzESnTk3jfU2nc9Mc0v7jefH3DB3sH
# HCkqsfZYb8m2werDqxpdEWtGhIycRRVjmmQa8wt610n/x/hA7YAgsiQsqLRIzJiV
# I9lJar9B0EYFNHqqamnx6x+xLwKPuuKkJ5qIvRM2BVGKbYb9x2K9cV4ESNea2uj5
# su8LQ1WvBVC/uv2IPwf5fhkoTR8vy6HnOCl7cP6NZh1FVJCpodoacdnD0wollB5Q
# k1ZgkfWsjndlBOEzXtYWMCSAK6v8LmPQbXpHtbkl00ARsVWqELCtmHrxvaGCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMTYyMDIyMDdaMC8GCSqGSIb3DQEJBDEi
# BCDPFVWrI0AszD8tqwshQYkra2NMXSV0RXnvj0NP6GLrRDANBgkqhkiG9w0BAQEF
# AASCAgBEhO5dYq7TIyzv9ihI/4a1zbQE09ixgAz0QGiEpA9cJfg+S2/mTxXUHExd
# x979z5umc+jASjpGoQspOrUevcL+wjie9j5scQzdjdCUECUej0tDHDMzIhTwzMvH
# xr6Xqw1Nfdowl00udRhZrhwZuKIRbEoh4O8SIQ+w2vZm4YLKDLPjgSuoi/5vvhg0
# zEW9pdMdz3ZsMAEJDs929aMfqsqlL+mGvf6F5bkZUlxBqUTv2ikSxywbcJdiOejp
# a/w6xE/2M+TrClSnm8Ze/ZZcp6XHwC43C5QeuQi1ELbKujwanC7+5bvRnSdqE5pA
# DivSFhiOnlAddRFHxW0/cOHgYtzvp2avBunVHDjd/gM9sXkuD6zjxzWYZq/fQPoH
# 0BXGv0gSR12T3cEai5CmPUoirAcyGNbp/1qeb1P0PVC3HOBtt5S3eaoieQ1D02xG
# 2DLOU4dujx+uAk5gxcvc4R/bWZsI5RjGu5SaJM1hln/rmk970rMDfsChy77/1Dba
# CtnZCKFZ8YQeIAXcc7Qua7kzHsRNuYC2mqbxr8l93dOipcKudAO6uyio1oNb+Cvs
# eBUD6mzlwJem+Fqy1qrXhnTpOY4zqwq9V+PuLeOZWhGGtLX1DqTFWox4ICGjupBc
# A08bTsh9j7IVLQ4wub3Uv/qvSB8ClCz0gewUXixm2Zc9B31BrQ==
# SIG # End signature block
