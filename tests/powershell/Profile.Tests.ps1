#Requires -Version 7.0
<#
.SYNOPSIS
    Pester tests for PowerShell profile configuration.

.DESCRIPTION
    Tests for PowerShell profile settings including winget tab completion,
    functions, aliases, and profile loading.

.NOTES
    Tests profile configuration without actually loading the profile to avoid side effects.
#>

BeforeAll {
    # Setup: Navigate to repository root
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    Push-Location $script:RepoRoot

    # Define paths
    $script:ProfilePath = Join-Path $script:RepoRoot "home\dot_config\powershell\profile.ps1"
    $script:AliasesPath = Join-Path $script:RepoRoot "home\dot_config\powershell\aliases.ps1"
    $script:ModulePath = Join-Path $script:RepoRoot "home\dot_config\powershell\modules\DotfilesHelpers"
    $script:ModulePublicPath = Join-Path $script:ModulePath "Public"
}

AfterAll {
    Pop-Location
}

Describe "PowerShell Profile Files" {
    It "profile.ps1 file should exist" {
        $script:ProfilePath | Should -Exist
    }

    It "DotfilesHelpers module directory should exist" {
        $script:ModulePath | Should -Exist
    }

    It "DotfilesHelpers module manifest should exist" {
        Join-Path $script:ModulePath "DotfilesHelpers.psd1" | Should -Exist
    }

    It "DotfilesHelpers module loader should exist" {
        Join-Path $script:ModulePath "DotfilesHelpers.psm1" | Should -Exist
    }

    It "aliases.ps1 file should exist" {
        $script:AliasesPath | Should -Exist
    }

    It "profile.ps1 should not be empty" {
        $content = Get-Content $script:ProfilePath -Raw
        $content | Should -Not -BeNullOrEmpty
        $content.Length | Should -BeGreaterThan 100
    }
}

Describe "PowerShell Completions" {
    BeforeAll {
        $script:CompletionsPath = Join-Path $script:RepoRoot "home\dot_config\powershell\completions"
        $script:WingetCompletionPath = Join-Path $script:CompletionsPath "winget.ps1"
        $script:ProfileContent = Get-Content $script:ProfilePath -Raw
    }

    Context "Completions Directory" {
        It "Completions directory should exist" {
            $script:CompletionsPath | Should -Exist
        }

        It "Profile should load completions from completions folder" {
            $script:ProfileContent | Should -Match "completions"
        }

        It "Profile should iterate through completion files" {
            $script:ProfileContent | Should -Match "Get-ChildItem.*\.ps1"
        }
    }

    Context "WinGet Completion" {
        It "Winget completion file should exist" {
            $script:WingetCompletionPath | Should -Exist
        }

        It "Winget completion should check for winget command" {
            $content = Get-Content $script:WingetCompletionPath -Raw
            $content | Should -Match "Get-Command winget"
        }

        It "Winget completion should register argument completer" {
            $content = Get-Content $script:WingetCompletionPath -Raw
            $content | Should -Match "Register-ArgumentCompleter.*-CommandName winget"
        }

        It "Winget completion should use winget complete command" {
            $content = Get-Content $script:WingetCompletionPath -Raw
            $content | Should -Match "winget complete"
        }

        It "Winget completion should handle UTF-8 encoding" {
            $content = Get-Content $script:WingetCompletionPath -Raw
            $content | Should -Match "System\.Text\.Utf8Encoding"
        }

        It "Winget completion should create completion results" {
            $content = Get-Content $script:WingetCompletionPath -Raw
            $content | Should -Match "System\.Management\.Automation\.CompletionResult"
        }
    }

    Context "oh-my-posh Completion" {
        BeforeAll {
            $script:OmpCompletionPath = Join-Path $script:CompletionsPath "oh-my-posh.ps1"
        }

        It "oh-my-posh completion file should exist" {
            $script:OmpCompletionPath | Should -Exist
        }

        It "oh-my-posh completion should check for oh-my-posh command" {
            $content = Get-Content $script:OmpCompletionPath -Raw
            $content | Should -Match "Get-Command oh-my-posh"
        }

        It "oh-my-posh completion should use a timeout guard" {
            $content = Get-Content $script:OmpCompletionPath -Raw
            $content | Should -Match "WaitForExit"
        }

        It "oh-my-posh completion should kill the process when timeout elapses" {
            $content = Get-Content $script:OmpCompletionPath -Raw
            $content | Should -Match "\.Kill\(\)"
        }

        It "oh-my-posh completion should support timeout override via env var" {
            $content = Get-Content $script:OmpCompletionPath -Raw
            $content | Should -Match "OMP_TIMEOUT_MS"
        }

        It "oh-my-posh completion should redirect output to temp file" {
            $content = Get-Content $script:OmpCompletionPath -Raw
            $content | Should -Match "GetTempFileName"
        }
    }

    Context "Task Completion" {
        BeforeAll {
            $script:TaskCompletionPath = Join-Path $script:CompletionsPath "task.ps1"
        }

        It "task completion file should exist" {
            $script:TaskCompletionPath | Should -Exist
        }

        It "task completion should check for task command" {
            $content = Get-Content $script:TaskCompletionPath -Raw
            $content | Should -Match "Get-Command task"
        }

        It "task completion should use a timeout guard" {
            $content = Get-Content $script:TaskCompletionPath -Raw
            $content | Should -Match "WaitForExit"
        }

        It "task completion should kill the process when timeout elapses" {
            $content = Get-Content $script:TaskCompletionPath -Raw
            $content | Should -Match "\.Kill\(\)"
        }

        It "task completion should support timeout override via env var" {
            $content = Get-Content $script:TaskCompletionPath -Raw
            $content | Should -Match "TASK_COMPLETION_TIMEOUT_MS"
        }

        It "task completion should redirect output to temp file" {
            $content = Get-Content $script:TaskCompletionPath -Raw
            $content | Should -Match "GetTempFileName"
        }
    }
}

Describe "Profile Configuration" {
    BeforeAll {
        $script:ProfileContent = Get-Content $script:ProfilePath -Raw
    }


    It "Profile should import DotfilesHelpers module" {
        $script:ProfileContent | Should -Match "DotfilesHelpers"
        $script:ProfileContent | Should -Match "Import-Module"
    }

    It "Profile should load aliases.ps1" {
        $script:ProfileContent | Should -Match "\. \`$PSScriptRoot\\aliases\.ps1"
    }

    It "Profile should define custom prompt function" {
        $script:ProfileContent | Should -Match "function prompt"
    }

    It "Profile should include git branch in prompt" {
        $script:ProfileContent | Should -Match "git rev-parse --abbrev-ref HEAD"
    }

    It "Profile should display welcome message" {
        $script:ProfileContent | Should -Match "PowerShell Profile Loaded"
    }

    It "Profile should configure the SOPS editor with wait semantics" {
        $script:ProfileContent | Should -Match '\$env:SOPS_EDITOR\s*=\s*"code --wait"'
    }

    It "Profile should check VS Code environment before changing directory" {
        # Verify the profile skips directory change in VS Code
        $script:ProfileContent | Should -Match 'TERM_PROGRAM.*vscode'
    }

    It "Profile should check current path for 'projects' directory" {
        # Verify the profile checks if path contains 'projects'
        $script:ProfileContent | Should -Match 'currentPath -notlike.*projects'
    }

    It "Profile should set location to projects folder" {
        # Verify the profile resolves the projects path and changes to it
        $script:ProfileContent | Should -Match 'Get-ProjectsPath'
        $script:ProfileContent | Should -Match 'Join-Path.*USERPROFILE.*projects'
        $script:ProfileContent | Should -Match 'Set-Location.*projectsPath'
    }

    It "Profile should import DotfilesHelpers before resolving the projects path" {
        # Get-ProjectsPath comes from the module, so the import has to happen first
        $importIndex = $script:ProfileContent.IndexOf('Import-Module $dotfilesModulePath')
        $projectsIndex = $script:ProfileContent.IndexOf('Get-ProjectsPath')

        $importIndex | Should -BeGreaterThan -1
        $projectsIndex | Should -BeGreaterThan $importIndex
    }

    It "Profile should verify projects folder exists before changing" {
        # Verify the profile tests for directory existence
        $script:ProfileContent | Should -Match 'Test-Path.*projectsPath'
    }

    It "Profile should cache git command availability at startup" {
        # git availability should be looked up once at profile load, not on every prompt render
        $script:ProfileContent | Should -Match '_gitCmd\s*=\s*Get-Command git'
    }

    It "Profile should use cached git command in prompt function" {
        # Prompt function should reference the cached command, not call Get-Command git directly
        $script:ProfileContent | Should -Match 'script:_gitCmd'
    }

    It "Profile should not call Get-Command git inside the prompt function" {
        # Ensure no per-render PATH scan inside the function body
        $promptBlock = ($script:ProfileContent -split 'function prompt')[1] -split '}' | Select-Object -First 1
        $promptBlock | Should -Not -Match 'Get-Command git'
    }

    It "Profile should import DotfilesHelpers module without -Force" {
        # -Force causes an unnecessary module re-import on every startup
        $script:ProfileContent | Should -Not -Match 'Import-Module.*-Force'
    }

    It "Profile should measure load time with a Stopwatch" {
        $script:ProfileContent | Should -Match 'Stopwatch'
    }

    It "Profile should report load time in the welcome message" {
        $script:ProfileContent | Should -Match 'loadTimeMs'
    }

    It "Profile welcome message should use ASCII instead of emoji" {
        # Emoji in .ps1 files can break parsing on systems without UTF-8 BOM
        $script:ProfileContent | Should -Not -Match '[^\x00-\x7F]'
    }
}

Describe "DotfilesHelpers Module" {
    BeforeAll {
        # Read all module public function files
        $script:ModuleContent = Get-ChildItem -Path $script:ModulePublicPath -Filter "*.ps1" |
            ForEach-Object { Get-Content $_.FullName -Raw } | Out-String

        # Intentionally private helpers defined in Public/*.ps1 but deliberately
        # NOT exported by the manifest. Add a function name here only if it is a
        # true internal helper (not meant to be called from a shell session).
        $script:PrivateHelpers = @(
            'Get-PackageCacheEnvironmentValue'
            'Set-PackageCacheEnvironmentValue'
            'Assert-PackageCacheNoReparsePoint'
            'Remove-JsonComment'
            'Get-WindowsTerminalSettingsPath'
            'Read-WindowsTerminalSettings'
            'Save-WindowsTerminalSettings'
            'Invoke-NerdFontInstaller'
            'Get-DotfilesSshHost'
            'ConvertFrom-SshConfigOutput'
            'Select-CopilotSshAzureVm'
            'Test-CopilotSshPort'
            'Get-CopilotSshConfirmation'
            'Wait-CopilotSshPort'
            'Invoke-CopilotSshAzureRecovery'
            'Test-CopilotSshPreflight'
            'Get-ChezmoiConfigTemplate'
            'Test-ChezmoiConfigChanged'
            'Get-ChezmoiExpectedBranch'
            'Get-ChezmoiBranchConfirmation'
            'Test-ChezmoiSourceBranch'
            'Get-GitCredentialSwitchConfirmation'
            'Get-WingetManifestPath'
            'Invoke-WingetPkgsGh'
            'Invoke-WingetPkgsApi'
            'Get-WingetSoakCutoffRef'
            'Get-WingetSoakedVersion'
            'Get-WingetVersionPublishedDate'
            'Format-WingetAge'
            'Select-WingetSoakTarget'
            'Get-WingetSoakPlan'
            'Invoke-WingetCountdown'
            'Invoke-GitHubCli'
            'Invoke-OnePasswordCli'
            'ConvertFrom-OnePasswordReference'
            'Test-OnePasswordSession'
            'Test-OnePasswordReference'
            'Test-GitHubCliReady'
            'Invoke-GitHubApi'
            'Get-GitHubRulesetList'
            'Resolve-GitHubRepoName'
            'Get-GitHubCurrentOwner'
            'ConvertFrom-DotfilesSecureString'
            'New-GitHubRulesetPayload'
            'Get-GitHubRulesetDesiredRule'
            'New-GitHubConfigDrift'
            'Test-GitHubPagesWorkflow'
            'Get-GitHubCredentialScope'
            'Get-GitHubEnvironmentState'
            'Get-GitHubReleaseEvidence'
            'Read-GitHubAppPrivateKeyFile'
            'Test-GitHubAppPrivateKeyBlock'
            'Test-GitHubAppPrivateKeyDer'
            'Invoke-SopsOpNative'
            'ConvertTo-SopsRedactedLine'
            'Test-SopsRemovedKey'
            'Get-SopsGitBashPath'
            'Get-SopsOpConfirmation'
            'Invoke-SopsOpStep'
            'Invoke-PasswordComparisonNative'
            'Get-PasswordComparisonCliPath'
            'Invoke-PasswordComparisonCli'
            'Split-PasswordComparisonJsonStream'
            'ConvertFrom-PasswordComparisonJson'
            'Get-PasswordComparisonHash'
            'ConvertTo-PasswordComparisonText'
            'Get-PasswordComparisonUrlKey'
            'Add-PasswordComparisonValue'
            'New-PasswordComparisonValueSet'
            'Test-PasswordComparisonValueSet'
            'Test-PasswordComparisonLabel'
            'Get-PasswordComparisonSshKeyHash'
            'Get-PasswordComparisonNoteLine'
            'Get-PasswordComparisonTitleKey'
            'Format-PasswordComparisonCategory'
            'ConvertTo-OnePasswordComparisonDigest'
            'ConvertTo-BitwardenComparisonDigest'
            'Get-PasswordComparisonScore'
            'Find-PasswordComparisonMatch'
            'New-PasswordComparisonFinding'
            'Test-PasswordComparisonField'
            'Get-PasswordComparisonPairFinding'
            'Get-OnePasswordComparisonItem'
            'Get-BitwardenComparisonItem'
            'Test-CdwtWindows'
            'Get-CdwtRoot'
            'Test-CdwtCheckout'
            'Get-CdwtFolderEntry'
            'New-CdwtPathSet'
            'Get-CdwtGitTarget'
            'ConvertTo-CdwtLocalPath'
            'ConvertFrom-CdwtPorcelain'
            'Get-CdwtGitEntry'
            'Merge-CdwtEntry'
            'Select-CdwtMatch'
            'Test-CdwtCanPick'
            'Select-CdwtWithFzf'
            'Format-CdwtEntry'
            'Get-CdwtCompletion'
        )

        # Discover every top-level function defined across the Public files using
        # the PowerShell parser (robust against comments / nested functions).
        $script:DefinedFunctions = Get-ChildItem -Path $script:ModulePublicPath -Filter "*.ps1" |
            ForEach-Object {
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$null)
                $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
            } | Select-Object -ExpandProperty Name

        # Functions that are expected to be exported (all public ones).
        $script:PublicFunctions = $script:DefinedFunctions | Where-Object { $_ -notin $script:PrivateHelpers }

        # The manifest's declared export list.
        $script:ManifestExports = (Import-PowerShellDataFile -Path (Join-Path $script:ModulePath "DotfilesHelpers.psd1")).FunctionsToExport
    }

    It "Module manifest should be importable" {
        { Test-ModuleManifest -Path (Join-Path $script:ModulePath "DotfilesHelpers.psd1") } | Should -Not -Throw
    }

    It "Module should export expected functions" {
        $manifest = Test-ModuleManifest -Path (Join-Path $script:ModulePath "DotfilesHelpers.psd1")
        $manifest.ExportedFunctions.Keys | Should -Contain 'Set-LocationUp'
        $manifest.ExportedFunctions.Keys | Should -Contain 'Reset-ChezmoiScripts'
        $manifest.ExportedFunctions.Keys | Should -Contain 'Test-WingetUpdates'
        $manifest.ExportedFunctions.Keys | Should -Contain 'Invoke-WingetUpgrade'
        $manifest.ExportedFunctions.Keys | Should -Contain 'Show-Aliases'
    }

    It "Every public function should be registered in the manifest FunctionsToExport" {
        $missing = $script:PublicFunctions | Where-Object { $_ -notin $script:ManifestExports }
        $missing | Should -BeNullOrEmpty -Because "these Public/*.ps1 functions are not listed in DotfilesHelpers.psd1 FunctionsToExport: $($missing -join ', ')"
    }

    It "Every manifest-exported function should be defined in a public file" {
        $undefined = $script:ManifestExports | Where-Object { $_ -notin $script:DefinedFunctions }
        $undefined | Should -BeNullOrEmpty -Because "these manifest exports have no matching function definition in Public/*.ps1: $($undefined -join ', ')"
    }

    It "Private helpers should not be exported by the manifest" {
        $leaked = $script:PrivateHelpers | Where-Object { $_ -in $script:ManifestExports }
        $leaked | Should -BeNullOrEmpty -Because "these helpers are meant to be private: $($leaked -join ', ')"
    }

    It "Should define Chezmoi utility functions" {
        $script:ModuleContent | Should -Match "function Reset-ChezmoiScripts"
        $script:ModuleContent | Should -Match "function Reset-ChezmoiEntries"
        $script:ModuleContent | Should -Match "function Invoke-ChezmoiSigning"
    }

    It "Should define navigation helpers" {
        $script:ModuleContent | Should -Match "function Set-LocationUp"
        $script:ModuleContent | Should -Match "function Set-LocationUpUp"
    }

    It "Should define system utilities" {
        $script:ModuleContent | Should -Match "function which"
        $script:ModuleContent | Should -Match "function touch"
        $script:ModuleContent | Should -Match "function mkcd"
    }

    It "Reset-ChezmoiScripts should delete scriptState bucket" {
        $script:ModuleContent | Should -Match "delete-bucket --bucket=scriptState"
    }

    It "Reset-ChezmoiEntries should delete entryState bucket" {
        $script:ModuleContent | Should -Match "delete-bucket --bucket=entryState"
    }

    It "Public directory should contain expected function files" {
        $publicFiles = Get-ChildItem -Path $script:ModulePublicPath -Filter "*.ps1" | Select-Object -ExpandProperty Name
        $publicFiles | Should -Contain 'Navigation.ps1'
        $publicFiles | Should -Contain 'SystemUtilities.ps1'
        $publicFiles | Should -Contain 'ChezmoiUtilities.ps1'
        $publicFiles | Should -Contain 'WingetUtilities.ps1'
        $publicFiles | Should -Contain 'ProfileManagement.ps1'
        $publicFiles | Should -Contain 'ModuleInstallation.ps1'
    }
}

Describe "PowerShell Aliases" {
    BeforeAll {
        $script:AliasesContent = Get-Content $script:AliasesPath -Raw
    }

    It "Should define navigation aliases" {
        $script:AliasesContent | Should -Match "Set-Alias.*\.\."
    }

    It "Should define ll alias for directory listing" {
        $script:AliasesContent | Should -Match "function ll"
    }

    It "Should define aliases function to list all aliases" {
        $script:AliasesContent | Should -Match "Set-Alias.*aliases.*Show-Aliases"
    }

    It "Show-Aliases function should exist in DotfilesHelpers module" {
        $moduleContent = Get-ChildItem -Path $script:ModulePublicPath -Filter "*.ps1" |
            ForEach-Object { Get-Content $_.FullName -Raw } | Out-String
        $moduleContent | Should -Match "function Show-Aliases"
    }
}

Describe "Profile fastfetch startup guard" {
    BeforeAll {
        $script:ProfileContent = Get-Content $script:ProfilePath -Raw
    }

    It "Profile should run fastfetch at startup" {
        $script:ProfileContent | Should -Match 'Get-Command fastfetch'
    }

    It "Profile should only run fastfetch in interactive sessions" {
        # Importing the module from a script must not print a system info banner.
        $script:ProfileContent | Should -Match '\[Environment\]::UserInteractive'
    }

    It "Profile should invoke fastfetch with a timeout guard" {
        # A bare `fastfetch` call that is not preceded by a CommandType check
        # would allow a hang to block the profile.
        $script:ProfileContent | Should -Match 'Start-Process'
        $script:ProfileContent | Should -Match 'WaitForExit'
    }

    It "Profile should kill fastfetch when the timeout elapses" {
        $script:ProfileContent | Should -Match '\$fastfetchProc\.Kill\(\)'
    }

    It "Profile should support overriding the fastfetch timeout via env var" {
        $script:ProfileContent | Should -Match 'FASTFETCH_TIMEOUT_MS'
    }

    It "Profile should only start fastfetch for Application or ExternalScript commands" {
        $script:ProfileContent | Should -Match 'CommandTypes\]::Application'
        $script:ProfileContent | Should -Match 'CommandTypes\]::ExternalScript'
    }

    It "Profile should no longer reference horizonfetch" {
        # Replaced by fastfetch, which is the tool the dotfiles actually install.
        $script:ProfileContent | Should -Not -Match 'horizonfetch'
    }

    It "Profile should tolerate fastfetch being absent" {
        # -ErrorAction SilentlyContinue plus the if () guard is what keeps a
        # light install (no fastfetch) from erroring on every shell start.
        $script:ProfileContent | Should -Match 'Get-Command fastfetch -ErrorAction SilentlyContinue'
    }

    It "Profile should refresh the fastfetch status cache via the module" {
        $script:ProfileContent | Should -Match 'Update-FastfetchStatusCache'
    }

    It "Profile should guard the status call so a broken cache cannot break the shell" {
        $script:ProfileContent | Should -Match 'Get-Command Update-FastfetchStatusCache -ErrorAction SilentlyContinue'
    }
}

Describe "Profile startup noise" {
    BeforeAll {
        $script:ProfileContent = Get-Content $script:ProfilePath -Raw
    }

    It "Profile should record whether fastfetch rendered" {
        $script:ProfileContent | Should -Match '\$script:_fastfetchShown = \$false'
        $script:ProfileContent | Should -Match '\$script:_fastfetchShown = \$true'
    }

    It "Profile should skip the welcome lines when fastfetch rendered" {
        # fastfetch already reports the shell and everything else worth knowing,
        # so the two extra lines are pure noise underneath its banner.
        $script:ProfileContent | Should -Match '-not \$script:_fastfetchShown'
    }

    It "Profile should not mark fastfetch as shown when it timed out" {
        # A killed fastfetch prints a notice instead of a banner, so the welcome
        # lines are still the only confirmation the profile loaded.
        $script:ProfileContent | Should -Match 'if \(-not \$fastfetchProc\.WaitForExit'
    }

    It "Profile should not mark fastfetch as shown when it exited non-zero" {
        # Exiting quickly is not the same as succeeding: a bad config leaves the
        # screen blank, and suppressing the welcome lines would look like a hang.
        $script:ProfileContent | Should -Match '\$fastfetchProc\.ExitCode -eq 0'
    }

    It "Profile should keep the welcome lines for installs without fastfetch" {
        $script:ProfileContent | Should -Match 'PowerShell Profile Loaded'
        $script:ProfileContent | Should -Match "Type 'aliases' to see available aliases"
    }
}

Describe "Profile Syntax Validation" {
    It "profile.ps1 should have valid PowerShell syntax" {
        {
            $null = [System.Management.Automation.PSParser]::Tokenize(
                (Get-Content $script:ProfilePath -Raw),
                [ref]$null
            )
        } | Should -Not -Throw
    }

    It "All DotfilesHelpers module files should have valid PowerShell syntax" {
        $moduleFiles = Get-ChildItem -Path $script:ModulePath -Filter "*.ps1" -Recurse
        $moduleFiles += Get-ChildItem -Path $script:ModulePath -Filter "*.psm1"
        foreach ($file in $moduleFiles) {
            {
                $null = [System.Management.Automation.PSParser]::Tokenize(
                    (Get-Content $file.FullName -Raw),
                    [ref]$null
                )
            } | Should -Not -Throw -Because "$($file.Name) should have valid syntax"
        }
    }

    It "aliases.ps1 should have valid PowerShell syntax" {
        {
            $null = [System.Management.Automation.PSParser]::Tokenize(
                (Get-Content $script:AliasesPath -Raw),
                [ref]$null
            )
        } | Should -Not -Throw
    }
}

# SIG # Begin signature block
# MIIfEQYJKoZIhvcNAQcCoIIfAjCCHv4CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBmElWW9JQB2S1f
# 14U80DqPQaMBSnHEqEhMSm0+Z1vG16CCGFQwggUWMIIC/qADAgECAhAQtuD2CsJx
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
# DQEJBDEiBCAUR/fkLmj/mScf0zmBtYUvhN9TpxrgBs/8Hd6eGG6H4jANBgkqhkiG
# 9w0BAQEFAASCAgAd9vzhZy96hEciBCBEk86FfgTmHiFG5quEapKtUcH22D1pYZuo
# WdWpe16HfUheO4SJzf8+ZzMOfyQabxYKDp72uG5ewoHjpEh4JrjL2SGog/hgzfSy
# ibmfmCdjkyTkFlyjQkch4WrSkv7/lyy9W+CrxuEm59LDBqZWpUNWdX3+8dhB2Pa/
# JFjyh7yWlBv0ZPNhEJI2SAl92Kc2r4faN5J/QYJyG4AZNbALw0NawV/u+o0zuIUa
# f1Gi1UthyyOsUZUoR08b2yUD+S5J9vRVdwLcetvdDh+K3Gmxf3pKNY2fQfzN3ibn
# cobbU0wk3sd5Ekpu+0MTMqAwBDHY/5Sa2TVTC7NNVSQVgF0cx21j7f3T3gsNVRXz
# Hp6I0F2f3BstRAWkP/s64+dATQM8W+o7f8k0M+0sVs75yxN0rhhcMr/qaAGCzi5o
# AX7wtsEHvxz67ZiJZbHzdVlB4Vw8T2bY4QwvGtf0iSIEDrrLfrC912xouElsep2E
# 8E9rn7JkFO6B7orv2EOTrdVH92mMmhADuJyfp3HZZn3zHEyEXPQTnok0C/FBHc4W
# zKF+/niw0JPcnYzbZzsU8h7GQFv13gbhLv8UzLAd+OCq1QY7LPUkzfs5jLNqjsC4
# /L6m9Pk8qObXxgOhPcTXQkdqTO8L+yiKpakYqxIVnmk4DJNUdjWT7pzpA6GCAyYw
# ggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYD
# VQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBH
# NCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO
# 28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcN
# AQcBMBwGCSqGSIb3DQEJBTEPFw0yNjExMzAxMjM4MDdaMC8GCSqGSIb3DQEJBDEi
# BCDOkuZ4OsfqfjK/ZDr/jE6CHQa2NzK5IlVeii+GVYIW/DANBgkqhkiG9w0BAQEF
# AASCAgAozPI0sPLfFHk+J/9igt1fPNIAgUZZpjYZdxN129mkvjBgSmRK1+9Gb5m/
# CrU4LaMiLJnBLy4hH7GCUk3/8pdMw2mOF3Raor+BqeyCz4xluLpmdmOaHO1BbcjK
# pWsEudVigc9jKxzegrJat7fD/VTHGOyCOAB2nRCAem/VZ/tWKobY8G6Jm+GoU9YO
# hkzZQDMl6RKnesB5r1LJYqqfcW9ESSha95SZXacNVc7Eepn6m2f4gUjKq0rnbile
# KITzKAlxpRl0ybYBrIY74qBIMebd4I8onjDJmmUwcITNBnzTl3WmM8FU1zHMN0r5
# Ws6zK4gICUB6A3RGbrNRm/6FdvedvW0bLRUm3PBctmFdqb/ShEE4kbmTC/UyYi0A
# 0XHWQHl03HHpi48+fubYBXX5ue0tR2dm4hpoUMRd9+HC8ZNCguBoyGtsrvjxcWz/
# 3OFof8flcgdjd5etZvwHjDnUNgNLkNbaHHYAp/1OieUtHqnM3WWOzZ4H4G+bME0b
# AE2+X4WZZrS2nSTdomw1EmvmOaQ+xZnue9Q5qBvALfG1S0hNZwtuWDBsuX/zDxTb
# Kb5+00zvM4oaJT1zY2tc/+W4ibHTCVllFPj6Uf8/zcDt9OgCz6TS8aRutn0L7zWc
# HtIkKTGkVLxndpk3hKI9DeL5z65YyOOBAVCggY+QC6g+6sdA+Q==
# SIG # End signature block
