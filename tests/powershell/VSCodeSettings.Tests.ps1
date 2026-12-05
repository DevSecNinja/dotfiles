#Requires -Version 5.1
<#
.SYNOPSIS
    Pester tests for the VS Code user settings helpers
    (Set-VSCodeLocalHistoryExclude) and the chezmoi script that applies them.

.DESCRIPTION
    Validates the merge-not-overwrite behavior against disposable fixture files:
    existing settings and comments survive, only missing patterns are added, the
    result stays valid JSONC, and a re-run changes nothing.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $modulePath = Join-Path $script:RepoRoot "home/dot_config/powershell/modules/DotfilesHelpers"
    Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force -DisableNameChecking

    $script:ArtifactsRoot = Join-Path $script:RepoRoot ".test-artifacts"
    $script:TestDir = New-Item -ItemType Directory -Path (Join-Path $script:ArtifactsRoot "vscode-settings-tests-$(Get-Random)") -Force
    $script:Patterns = @('**/secret*.sops.env', '**/Temp/*/secret*.sops.env')
    $script:Key = 'workbench.localHistory.exclude'

    function script:ConvertFrom-Jsonc {
        param([string]$Text)
        & (Get-Module DotfilesHelpers) { param($t) (Remove-JsonComment -Text $t) | ConvertFrom-Json } $Text
    }

    function script:Read-Names {
        param([string]$Path)
        $json = script:ConvertFrom-Jsonc -Text (Get-Content -LiteralPath $Path -Raw)
        return @($json.PSObject.Properties[$script:Key].Value.PSObject.Properties.Name)
    }
}

AfterAll {
    if (Test-Path $script:TestDir) {
        Remove-Item -Recurse -Force $script:TestDir.FullName -ErrorAction SilentlyContinue
    }
    if ((Test-Path $script:ArtifactsRoot) -and -not (Get-ChildItem -LiteralPath $script:ArtifactsRoot -Force -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $script:ArtifactsRoot -Force -ErrorAction SilentlyContinue
    }
}

Describe "Set-VSCodeLocalHistoryExclude Function" -Tag "Unit" {
    BeforeEach {
        $script:settingsPath = Join-Path $script:TestDir.FullName "settings-$(Get-Random).json"
    }

    AfterEach {
        Remove-Item -Path "$($script:settingsPath)*" -ErrorAction SilentlyContinue
    }

    It "Should skip a missing settings file" {
        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath
        $result | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:settingsPath | Should -BeFalse
    }

    It "Should create the key and keep other settings and comments" {
        $original = @'
// user settings
{
    "editor.fontSize": 14, // keep me
    /* block */ "files.autoSave": "afterDelay"
}
'@
        [System.IO.File]::WriteAllText($script:settingsPath, $original)

        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath

        $result.Status | Should -Be 'Updated'
        Read-Names -Path $script:settingsPath | Should -Be $script:Patterns
        $text = Get-Content -LiteralPath $script:settingsPath -Raw
        $text | Should -Match '// user settings'
        $text | Should -Match '// keep me'
        $text | Should -Match '/\* block \*/'
        $json = script:ConvertFrom-Jsonc -Text $text
        $json.'editor.fontSize' | Should -Be 14
        $json.'files.autoSave' | Should -Be 'afterDelay'
    }

    It "Should merge into an existing key without dropping entries" {
        '{ "workbench.localHistory.exclude": { "**/*.log": true }, "a": 1 }' |
            Set-Content -LiteralPath $script:settingsPath -Encoding utf8

        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath

        $result.Status | Should -Be 'Updated'
        Read-Names -Path $script:settingsPath | Should -Contain '**/*.log'
        Read-Names -Path $script:settingsPath | Should -Contain '**/secret*.sops.env'
        ((Get-Content -LiteralPath $script:settingsPath -Raw | ConvertFrom-Json).a) | Should -Be 1
    }

    It "Should fill an empty existing key and an empty file object" {
        '{ "workbench.localHistory.exclude": {} }' | Set-Content -LiteralPath $script:settingsPath -Encoding utf8
        (Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath).Status | Should -Be 'Updated'
        Read-Names -Path $script:settingsPath | Should -Be $script:Patterns

        '{}' | Set-Content -LiteralPath $script:settingsPath -Encoding utf8
        (Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath).Status | Should -Be 'Updated'
        Read-Names -Path $script:settingsPath | Should -Be $script:Patterns
    }

    It "Should ignore a commented-out copy of the key" {
        $original = "{`n    // `"workbench.localHistory.exclude`": { `"x`": true }`n    `"a`": 1`n}"
        [System.IO.File]::WriteAllText($script:settingsPath, $original)

        (Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath).Status | Should -Be 'Updated'
        Read-Names -Path $script:settingsPath | Should -Be $script:Patterns
    }

    It "Should be idempotent and not rewrite the file on a second run" {
        '{ "a": 1 }' | Set-Content -LiteralPath $script:settingsPath -Encoding utf8
        Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath | Out-Null
        $before = Get-Content -LiteralPath $script:settingsPath -Raw

        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath

        $result.Status | Should -Be 'AlreadySet'
        (Get-Content -LiteralPath $script:settingsPath -Raw) | Should -Be $before
    }

    It "Should leave an explicit false value alone" {
        '{ "workbench.localHistory.exclude": { "**/secret*.sops.env": false } }' |
            Set-Content -LiteralPath $script:settingsPath -Encoding utf8

        $result = Set-VSCodeLocalHistoryExclude -Pattern @('**/secret*.sops.env') -SettingsPath $script:settingsPath

        $result.Status | Should -Be 'AlreadySet'
    }

    It "Should write a backup next to a changed file and use the file's line endings" {
        [System.IO.File]::WriteAllText($script:settingsPath, "{`r`n    `"a`": 1`r`n}`r`n")

        Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath | Out-Null

        @(Get-ChildItem -Path "$($script:settingsPath).*.bak").Count | Should -Be 1
        $text = Get-Content -LiteralPath $script:settingsPath -Raw
        ($text -replace "`r`n", '') | Should -Not -Match "`n"
    }

    It "Should report an error and leave an unparseable file untouched" {
        $broken = '{ "a": '
        [System.IO.File]::WriteAllText($script:settingsPath, $broken)

        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath -WarningAction SilentlyContinue

        $result.Status | Should -Be 'Error'
        (Get-Content -LiteralPath $script:settingsPath -Raw) | Should -Be $broken
    }

    It "Should not write anything under -WhatIf" {
        $original = '{ "a": 1 }'
        [System.IO.File]::WriteAllText($script:settingsPath, $original)

        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath -WhatIf

        $result.Status | Should -Be 'WhatIf'
        (Get-Content -LiteralPath $script:settingsPath -Raw) | Should -Be $original
    }

    It "Should add to the top-level key, not a same-named key in a nested object" {
        $original = '{ "nested": { "workbench.localHistory.exclude": { "x": true } }, "workbench.localHistory.exclude": { "y": true } }'
        [System.IO.File]::WriteAllText($script:settingsPath, $original)

        $result = Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath

        $result.Status | Should -Be 'Updated'
        $json = script:ConvertFrom-Jsonc -Text (Get-Content -LiteralPath $script:settingsPath -Raw)
        @($json.nested.'workbench.localHistory.exclude'.PSObject.Properties.Name) | Should -Be @('x')
        Read-Names -Path $script:settingsPath | Should -Contain 'y'
        Read-Names -Path $script:settingsPath | Should -Contain '**/secret*.sops.env'
    }

    It "Should keep non-ASCII text in a BOM-less UTF-8 file intact" {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($script:settingsPath, "{ `"a`": `"caf$([char]0xE9) $([char]0x20AC)`" }", $utf8)

        Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath | Out-Null

        $text = [System.IO.File]::ReadAllText($script:settingsPath, $utf8)
        $text | Should -Match "caf$([char]0xE9) $([char]0x20AC)"
    }

    It "Should create a missing settings file only with -CreateIfMissing and an existing directory" {
        Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $script:settingsPath -CreateIfMissing | Select-Object -ExpandProperty Status | Should -Be 'Updated'
        Read-Names -Path $script:settingsPath | Should -Be $script:Patterns
        @(Get-ChildItem -Path "$($script:settingsPath).*.bak" -ErrorAction SilentlyContinue).Count | Should -Be 0

        $orphan = Join-Path $script:TestDir.FullName "no-such-dir-$(Get-Random)\settings.json"
        Set-VSCodeLocalHistoryExclude -Pattern $script:Patterns -SettingsPath $orphan -CreateIfMissing | Should -BeNullOrEmpty
        Test-Path -LiteralPath $orphan | Should -BeFalse
    }

    It "Should not overwrite a file that appears after the existence check when creating" {
        # Simulate the race: the file exists although the helper believed it was absent.
        $path = $script:settingsPath
        $original = '{ "other": 1 }'
        $result = & (Get-Module DotfilesHelpers) {
            param($p, $patterns, $content)
            Mock Test-Path { $false } -ParameterFilter { $LiteralPath -eq $p -and -not $PathType }
            Mock Test-Path { $true } -ParameterFilter { $PathType -eq 'Container' }
            [System.IO.File]::WriteAllText($p, $content)
            Set-VSCodeLocalHistoryExclude -Pattern $patterns -SettingsPath $p -CreateIfMissing -WarningAction SilentlyContinue
        } $path $script:Patterns $original

        $result.Status | Should -Be 'Error'
        [System.IO.File]::ReadAllText($path) | Should -Be $original
    }
}

Describe "Test-VSCodeLocalHistoryExcluded Function" -Tag "Unit" {
    BeforeEach {
        $script:settingsPath = Join-Path $script:TestDir.FullName "check-$(Get-Random).json"
    }

    It "Should be true only for an active entry set to true" -ForEach @(
        @{ Text = '{ "workbench.localHistory.exclude": { "**/secret*.sops.env": true } }'; Expected = $true }
        @{ Text = '{ "workbench.localHistory.exclude": { "**/secret*.sops.env": false } }'; Expected = $false }
        @{ Text = "{ // `"workbench.localHistory.exclude`": { `"**/secret*.sops.env`": true }`n}"; Expected = $false }
        @{ Text = '{ "workbench.localHistory.exclude": { "**/other": true } }'; Expected = $false }
        @{ Text = '{ not json'; Expected = $false }
    ) {
        [System.IO.File]::WriteAllText($script:settingsPath, $Text)
        $actual = & (Get-Module DotfilesHelpers) { param($p) Test-VSCodeLocalHistoryExcluded -SettingsPath $p -Pattern '**/secret*.sops.env' } $script:settingsPath
        $actual | Should -Be $Expected
    }

    It "Should be false for a missing file" {
        & (Get-Module DotfilesHelpers) { param($p) Test-VSCodeLocalHistoryExcluded -SettingsPath $p -Pattern 'x' } $script:settingsPath | Should -BeFalse
    }
}

Describe "VS Code Local History exclude chezmoi script" -Tag "Unit" {
    BeforeAll {
        $script:ScriptPath = Join-Path $script:RepoRoot "home/.chezmoiscripts/windows/run_onchange_50-set-vscode-local-history-exclude.ps1"
        $script:ScriptContent = Get-Content -LiteralPath $script:ScriptPath -Raw
    }

    It "Should exist as a native (non-template) script" {
        Test-Path $script:ScriptPath | Should -BeTrue
        $script:ScriptPath | Should -Not -Match '\.tmpl$'
    }

    It "Should exclude the sops editor file patterns" {
        $script:ScriptContent | Should -Match ([regex]::Escape("'**/secret*.sops.env'"))
        $script:ScriptContent | Should -Match 'AppData/Local/Temp'
    }

    It "Should call the helper" {
        $script:ScriptContent | Should -Match 'Set-VSCodeLocalHistoryExclude\s+-Pattern'
    }

    It "Should create a missing settings file and fail on an error result so chezmoi retries" {
        $script:ScriptContent | Should -Match '-CreateIfMissing'
        $script:ScriptContent | Should -Match "Status -eq 'Error'"
        $script:ScriptContent | Should -Match 'exit 1'
    }

    It "Should contain only ASCII" {
        $script:ScriptContent | Should -Not -Match '[^\x00-\x7F]'
    }
}
