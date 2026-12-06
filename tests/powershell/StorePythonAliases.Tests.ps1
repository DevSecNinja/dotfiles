BeforeAll {
    $repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $repoRoot "home\.chezmoiscripts\windows\run_always_disable-store-python-aliases.ps1") -SkipApply

    function New-AliasBuffer {
        param(
            [string]$Family = "Microsoft.DesktopAppInstaller_8wekyb3d8bbwe",
            [uint32]$Version = 3
        )
        $text = "$Family`0$Family!Python`0C:\Program Files\WindowsApps\AppInstaller\python.exe`0"
        $payload = [BitConverter]::GetBytes($Version) + [Text.Encoding]::Unicode.GetBytes($text)
        return ,([BitConverter]::GetBytes([uint32]0x8000001BUL) +
            [BitConverter]::GetBytes([uint16]$payload.Length) + [byte[]]@(0, 0) + $payload)
    }
}

Describe "Store Python alias cleanup" -Tag "Unit" {
    BeforeEach {
        Mock Get-WindowsAppAliasData { return ,(New-AliasBuffer) }
        Mock Remove-Item {}
        Mock Write-Information {}
        Mock Write-Warning {}
    }

    It "removes only the two top-level App Installer Python aliases" {
        $result = @(Remove-StorePythonAlias -LocalAppData "C:\Users\Test\AppData\Local" -OnWindows $true)
        $result.Status | Should -Be @("Removed", "Removed")
        Should -Invoke Remove-Item -Times 2 -Exactly -ParameterFilter {
            $LiteralPath -in @(
                "C:\Users\Test\AppData\Local\Microsoft\WindowsApps\python.exe",
                "C:\Users\Test\AppData\Local\Microsoft\WindowsApps\python3.exe"
            ) -and $Force -and -not $Recurse
        }
    }

    It "is idempotent and handles aliases recreated by updates" {
        $script:aliasesPresent = $true
        Mock Get-WindowsAppAliasData {
            if ($script:aliasesPresent) { return ,(New-AliasBuffer) }
            return $null
        }
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true).Status |
            Should -Be @("Removed", "Removed")
        $script:aliasesPresent = $false
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true).Status |
            Should -Be @("Missing", "Missing")
        $script:aliasesPresent = $true
        Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true | Out-Null
        Should -Invoke Remove-Item -Times 4 -Exactly
    }

    It "preserves ordinary files including empty files" {
        Mock Get-WindowsAppAliasData { return ,([byte[]]@()) }
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true).Status |
            Should -Be @("Preserved", "Preserved")
        Should -Invoke Remove-Item -Times 0 -Exactly
    }

    It "preserves real Python package aliases" {
        Mock Get-WindowsAppAliasData { return ,(New-AliasBuffer -Family "PythonSoftwareFoundation.Python.3.14_test") }
        Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true | Out-Null
        Should -Invoke Remove-Item -Times 0 -Exactly
    }

    It "warns and preserves malformed alias data" {
        Mock Get-WindowsAppAliasData { return ,([byte[]]@(1, 2)) }
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true).Status |
            Should -Be @("Failed", "Failed")
        Should -Invoke Write-Warning -Times 2 -Exactly
        Should -Invoke Remove-Item -Times 0 -Exactly
    }

    It "continues after a deletion failure on the first alias" {
        Mock Remove-Item { throw "Access denied" } -ParameterFilter { $LiteralPath -like "*\python.exe" }
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true).Status |
            Should -Be @("Failed", "Removed")
        Should -Invoke Write-Warning -Times 1 -Exactly
    }

    It "continues after an inspection failure on the first alias" {
        Mock Get-WindowsAppAliasData { throw "Access denied" } -ParameterFilter { $LiteralPath -like "*\python.exe" }
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true).Status |
            Should -Be @("Failed", "Removed")
    }

    It "does not remove aliases under WhatIf" {
        (Remove-StorePythonAlias -LocalAppData "C:\Users\Test" -OnWindows $true -WhatIf).Status |
            Should -Be @("WhatIf", "WhatIf")
        Should -Invoke Remove-Item -Times 0 -Exactly
    }

    It "skips silently on non-Windows" {
        Remove-StorePythonAlias -OnWindows $false | Should -BeNullOrEmpty
        Should -Invoke Get-WindowsAppAliasData -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It "warns without touching files when LOCALAPPDATA is missing" {
        Remove-StorePythonAlias -LocalAppData "" -OnWindows $true | Should -BeNullOrEmpty
        Should -Invoke Get-WindowsAppAliasData -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly
    }
}

Describe "AppExecLink identity parser" -Tag "Unit" {
    It "recognizes the App Installer identity" {
        Test-AppInstallerPythonAlias -Data (New-AliasBuffer) | Should -BeTrue
    }

    It "rejects unknown versions" {
        { Test-AppInstallerPythonAlias -Data (New-AliasBuffer -Version 4) } | Should -Throw
    }

    It "preserves other reparse tags" {
        $data = New-AliasBuffer
        [BitConverter]::GetBytes([uint32]0xA000000CUL).CopyTo($data, 0)
        Test-AppInstallerPythonAlias -Data $data | Should -BeFalse
    }

    It "rejects truncated payloads" {
        $data = New-AliasBuffer
        { Test-AppInstallerPythonAlias -Data $data[0..($data.Length - 3)] } | Should -Throw
    }
}
