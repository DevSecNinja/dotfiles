#Requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock parameter blocks mirror the real signatures; not every mock uses every parameter.')]
param()
<#
.SYNOPSIS
    Pester tests for Test-PasswordMigration (1Password pre-migration checker).

.DESCRIPTION
    The op CLI is never run. Invoke-PasswordMigrationNative is mocked with
    fixture JSON shaped like `op vault list`, `op item list` and
    `op item get -` output (tests/powershell/fixtures/password-migration).
    The fixtures hold no real vault data; every secret-looking value is the
    sentinel FIXTURE-SECRET-DO-NOT-PRINT, which must never appear in output.

    The process wrapper itself is exercised against the running PowerShell
    executable, so stdin/stdout/stderr, exit codes and the timeout are real.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $modulePath = Join-Path $script:RepoRoot 'home/dot_config/powershell/modules/DotfilesHelpers'
    Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force -DisableNameChecking

    $script:FixtureDir = Join-Path $PSScriptRoot 'fixtures/password-migration'
    $script:Sentinel = 'FIXTURE-SECRET-DO-NOT-PRINT'

    function script:Get-Fixture {
        param([string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))
        # Long values are generated here so the fixture stays readable.
        return $text.Replace('{{NOTES_8912}}', ('n' * 8912)).
        Replace('{{NOTES_7100}}', ('m' * 7100)).
        Replace('{{FIELD_4000}}', ('v' * 4000)).
        Replace('{{SSH_4000}}', ('k' * 4000)).
        Replace('{{PFX_BASE64}}', $script:PfxBase64)
    }

    # A 3,000-byte binary blob as base64 (4,000 chars), like a PFX in a field.
    $script:PfxBase64 = [Convert]::ToBase64String([byte[]](0..2999 | ForEach-Object { ($_ * 7 + 13) % 256 }))

    # Routes a mocked op call to a canned result, based on its arguments.
    function script:Get-OpResponse {
        param([string[]]$ArgumentList, [hashtable]$Overrides = @{})

        $joined = $ArgumentList -join ' '
        foreach ($key in $Overrides.Keys) {
            if ($joined -like $key) { return $Overrides[$key] }
        }
        $ok = { param($out) [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = ''; TimedOut = $false } }
        switch -Wildcard ($joined) {
            '--version' { return & $ok "2.32.0`n" }
            'vault list*' { return & $ok (script:Get-Fixture 'vault-list.json') }
            'item list --vault vaultprivate00000000000001*' { return & $ok (script:Get-Fixture 'item-list-private.json') }
            'item list --vault vaultshared000000000000002*' { return & $ok (script:Get-Fixture 'item-list-shared.json') }
            'item get -*' { return $null }
        }
        throw "Unexpected op call in test: $joined"
    }
}

Describe 'Test-PasswordMigration is exported' {
    It 'is listed in the module manifest' {
        $manifest = Import-PowerShellDataFile -Path (Join-Path $script:RepoRoot 'home/dot_config/powershell/modules/DotfilesHelpers/DotfilesHelpers.psd1')
        $manifest.FunctionsToExport | Should -Contain 'Test-PasswordMigration'
    }
}

Describe 'Get-BitwardenMaxPlaintextLength' {
    It 'gives <Expected> plaintext bytes for a <Limit> encrypted-char limit' -ForEach @(
        @{ Limit = 1000; Expected = 687 }
        @{ Limit = 5000; Expected = 3695 }
        @{ Limit = 10000; Expected = 7439 }
    ) {
        InModuleScope DotfilesHelpers -Parameters @{ Limit = $Limit } {
            Get-BitwardenMaxPlaintextLength -EncryptedLimit $Limit
        } | Should -Be $Expected
    }

    It 'matches the real length of a Bitwarden type 2 EncString at the boundary' {
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Key = New-Object byte[] 32
        $aes.IV = New-Object byte[] 16
        foreach ($limit in 1000, 5000, 10000) {
            $max = InModuleScope DotfilesHelpers -Parameters @{ Limit = $limit } { Get-BitwardenMaxPlaintextLength -EncryptedLimit $Limit }
            foreach ($size in $max, ($max + 1)) {
                $cipher = $aes.CreateEncryptor().TransformFinalBlock((New-Object byte[] $size), 0, $size)
                # "2." + IV + "|" + ciphertext + "|" + MAC, all base64.
                $encLength = 2 + 24 + 1 + [Convert]::ToBase64String($cipher).Length + 1 + 44
                if ($size -eq $max) { $encLength | Should -BeLessOrEqual $limit }
                else { $encLength | Should -BeGreaterThan $limit }
            }
        }
    }
}

Describe 'ConvertFrom-PasswordMigrationJson' {
    It 'splits back-to-back objects, ignoring braces and escaped quotes inside strings' {
        $text = "{`"id`":`"a`",`"t`":`"x}{\`"`"}`n{`"id`":`"b`"}"
        $result = InModuleScope DotfilesHelpers -Parameters @{ Text = $text } {
            @(ConvertFrom-PasswordMigrationJson -Text $Text -Operation 'test')
        }
        $result.Count | Should -Be 2
        $result[1].id | Should -Be 'b'
    }

    It 'returns every element of a JSON array' {
        $result = InModuleScope DotfilesHelpers {
            @(ConvertFrom-PasswordMigrationJson -Text '[{"id":"a"},{"id":"b"},{"id":"c"}]' -Operation 'test')
        }
        $result.Count | Should -Be 3
    }

    It 'returns nothing for an empty array or empty output' -ForEach @(@{ Text = '[]' }, @{ Text = '' }, @{ Text = "  `n" }) {
        $result = InModuleScope DotfilesHelpers -Parameters @{ Text = $Text } {
            @(ConvertFrom-PasswordMigrationJson -Text $Text -Operation 'test')
        }
        $result.Count | Should -Be 0
    }

    It 'throws without quoting the output when the JSON is <Case>' -ForEach @(
        @{ Case = 'truncated'; Text = '{"password":"FIXTURE-SECRET-DO-NOT-PRINT"' }
        @{ Case = 'surrounded by text'; Text = 'oops {"password":"FIXTURE-SECRET-DO-NOT-PRINT"}' }
        @{ Case = 'invalid inside an object'; Text = '{"password":FIXTURE-SECRET-DO-NOT-PRINT}' }
    ) {
        $message = InModuleScope DotfilesHelpers -Parameters @{ Text = $Text } {
            try { ConvertFrom-PasswordMigrationJson -Text $Text -Operation 'op item get'; 'no error' }
            catch { $_.Exception.Message }
        }
        $message | Should -Not -Be 'no error'
        $message | Should -Not -Match $script:Sentinel
    }
}

Describe 'Invoke-PasswordMigrationNative' {
    BeforeAll {
        $script:Pwsh = (Get-Process -Id $PID).Path
    }

    It 'sends stdin as UTF-8 and keeps stdout, stderr and the exit code apart' {
        $command = '$ms = New-Object IO.MemoryStream; [Console]::OpenStandardInput().CopyTo($ms); ' +
        '$b = [Text.Encoding]::UTF8.GetBytes("out:" + $ms.Length + ":" + [char]0xE9); $o = [Console]::OpenStandardOutput(); $o.Write($b, 0, $b.Length); $o.Flush(); ' +
        '[Console]::Error.Write("err-text"); exit 3'
        $inputText = "{}" + [char]0xE9
        $result = InModuleScope DotfilesHelpers -Parameters @{ Exe = $script:Pwsh; Cmd = $command; InputText = $inputText } {
            Invoke-PasswordMigrationNative -FilePath $Exe -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $Cmd) -InputText $InputText -TimeoutSeconds 60
        }
        $result.ExitCode | Should -Be 3
        $result.TimedOut | Should -BeFalse
        $result.StdOut | Should -Be ("out:4:" + [char]0xE9)
        $result.StdErr | Should -Match 'err-text'
    }

    It 'kills a process that outlives the timeout and reports TimedOut' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = InModuleScope DotfilesHelpers -Parameters @{ Exe = $script:Pwsh } {
            Invoke-PasswordMigrationNative -FilePath $Exe -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 60') -TimeoutSeconds 2
        }
        $watch.Stop()
        $result.TimedOut | Should -BeTrue
        $result.ExitCode | Should -Not -Be 0
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
    }

    It 'still times out when the child never reads a large stdin' {
        # 4 MB is far beyond any pipe buffer, so a blocking write would hang.
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = InModuleScope DotfilesHelpers -Parameters @{ Exe = $script:Pwsh; InputText = ('x' * 4MB) } {
            Invoke-PasswordMigrationNative -FilePath $Exe -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 60') -InputText $InputText -TimeoutSeconds 3
        }
        $watch.Stop()
        $result.TimedOut | Should -BeTrue
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
    }
}

Describe 'Invoke-PasswordMigrationOp' {
    It 'returns stdout when op succeeds' {
        Mock -ModuleName DotfilesHelpers Invoke-PasswordMigrationNative { [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = ''; TimedOut = $false } }
        InModuleScope DotfilesHelpers {
            Invoke-PasswordMigrationOp -OpPath 'op' -Arguments @('vault', 'list') -Operation 'Listing vaults'
        } | Should -Be '[]'
    }

    It 'explains <Case> and never quotes stdout' -ForEach @(
        @{ Case = 'an approval timeout'; StdErr = '[ERROR] 2027/01/01 12:00:00 authorization timeout'; Expected = 'approval timed out' }
        @{ Case = 'a dismissed prompt'; StdErr = '[ERROR] authorization prompt dismissed, please try again'; Expected = 'prompt was dismissed' }
        @{ Case = 'a signed-out CLI'; StdErr = '[ERROR] account is not signed in'; Expected = 'op signin' }
        @{ Case = 'an unknown vault'; StdErr = '[ERROR] "Nope" isn''t a vault in this account.'; Expected = 'op vault list' }
        @{ Case = 'an empty error'; StdErr = ''; Expected = 'no error output' }
    ) {
        $script:MockStdErr = $StdErr
        Mock -ModuleName DotfilesHelpers Invoke-PasswordMigrationNative {
            [pscustomobject]@{ ExitCode = 1; StdOut = '{"password":"FIXTURE-SECRET-DO-NOT-PRINT"}'; StdErr = $script:MockStdErr; TimedOut = $false }
        }
        $message = InModuleScope DotfilesHelpers {
            try { Invoke-PasswordMigrationOp -OpPath 'op' -Arguments @('item', 'get', '-') -Operation 'Reading items'; 'no error' }
            catch { $_.Exception.Message }
        }
        $message | Should -Match 'Reading items failed \(op exit code 1\)'
        $message | Should -Match ([regex]::Escape($Expected))
        $message | Should -Not -Match $script:Sentinel
    }

    It 'throws a clear message when op times out' {
        Mock -ModuleName DotfilesHelpers Invoke-PasswordMigrationNative { [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = ''; TimedOut = $true } }
        { InModuleScope DotfilesHelpers { Invoke-PasswordMigrationOp -OpPath 'op' -Arguments @('vault', 'list') -Operation 'Listing vaults' -TimeoutSeconds 30 } } |
            Should -Throw '*did not finish within 30 seconds*approve*'
    }
}

Describe 'Get-PasswordMigrationOpPath' {
    It 'throws with install guidance when op is not on PATH' {
        Mock -ModuleName DotfilesHelpers Get-Command { $null } -ParameterFilter { $Name -eq 'op' }
        { InModuleScope DotfilesHelpers { Get-PasswordMigrationOpPath } } | Should -Throw '*1Password CLI (op) was not found*'
    }
}

Describe 'Test-PasswordMigration against fixture vaults' {
    BeforeAll {
        $script:OpCalls = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName DotfilesHelpers Get-PasswordMigrationOpPath { 'op' }
        Mock -ModuleName DotfilesHelpers Invoke-PasswordMigrationNative {
            $script:OpCalls.Add([pscustomobject]@{ Args = @($ArgumentList); InputText = $InputText })
            $joined = $ArgumentList -join ' '
            if ($joined -like 'item get -*') {
                $vaultId = ($InputText | ConvertFrom-Json)[0].vault.id
                $name = if ($vaultId -eq 'vaultprivate00000000000001') { 'item-get-private.json' } else { 'item-get-shared.json' }
                return [pscustomobject]@{ ExitCode = 0; StdOut = (script:Get-Fixture $name); StdErr = ''; TimedOut = $false }
            }
            script:Get-OpResponse -ArgumentList $ArgumentList
        }

        $script:Host6 = Test-PasswordMigration -Target Bitwarden, ApplePasswords, ApplePasswordsCsv 6>&1
        $script:Findings = @($script:Host6 | Where-Object { $_.PSObject.TypeNames -contains 'DotfilesHelpers.PasswordMigrationFinding' })
        $script:HostText = ($script:Host6 | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$_" }) -join "`n"
    }

    It 'flags <Title> for <Target>: <Rule> (<Severity>)' -ForEach @(
        @{ Target = 'Bitwarden'; Title = 'Long notes'; Rule = 'Field too long'; Severity = 'Error'; Detail = 'notes 8,912 bytes > 7,439 (limit 10,000 encrypted chars)' }
        @{ Target = 'Bitwarden'; Title = 'Recovery codes'; Rule = 'Field too long'; Severity = 'Error'; Detail = "field 'recovery codes' value 4,000 bytes > 3,695" }
        @{ Target = 'Bitwarden'; Title = 'Deploy key'; Rule = 'Field too long'; Severity = 'Error'; Detail = 'SSH private key 4,000 bytes > 3,695' }
        @{ Target = 'Bitwarden'; Title = 'Client certificate'; Rule = 'Field too long'; Severity = 'Error'; Detail = "field 'client.pfx' value 4,000 bytes > 3,695 (limit 5,000 encrypted chars); looks like base64/PEM data (a PFX or certificate?): move it to a file attachment" }
        @{ Target = 'Bitwarden'; Title = 'Near limit notes'; Rule = 'Field near limit'; Severity = 'Warning'; Detail = 'notes 7,100 bytes, near the 7,439 limit (safe up to 6,992)' }
        @{ Target = 'Bitwarden'; Title = 'Tax return'; Rule = 'Item skipped by importer'; Severity = 'Error'; Detail = 'only file attachments: the importer ignores files, so the item is skipped' }
        @{ Target = 'Bitwarden'; Title = 'Legacy DSA key'; Rule = 'Item skipped by importer'; Severity = 'Error'; Detail = "SSH key type 'ssh-dss' can't be converted" }
        @{ Target = 'Bitwarden'; Title = 'Recovery codes'; Rule = 'File attachments dropped'; Severity = 'Warning'; Detail = '1 file attachment(s) dropped: the importer ignores files' }
        @{ Target = 'Bitwarden'; Title = 'Two codes'; Rule = 'Extra one-time passwords dropped'; Severity = 'Info'; Detail = '2 one-time passwords' }
        @{ Target = 'Bitwarden'; Title = 'Archived login'; Rule = 'Archived item imported as active'; Severity = 'Info'; Detail = 'archived in 1Password' }
        @{ Target = 'ApplePasswords'; Title = 'Recovery codes'; Rule = 'Custom fields dropped'; Severity = 'Warning'; Detail = "1 custom field(s) dropped: 'recovery codes'" }
        @{ Target = 'ApplePasswords'; Title = 'Recovery codes'; Rule = 'File attachments dropped'; Severity = 'Warning'; Detail = '1 file attachment(s)' }
        @{ Target = 'ApplePasswords'; Title = 'Recovery codes'; Rule = 'Extra websites dropped'; Severity = 'Info'; Detail = '2 websites' }
        @{ Target = 'ApplePasswords'; Title = 'No website'; Rule = 'No website URL'; Severity = 'Info'; Detail = 'no website URL' }
        @{ Target = 'ApplePasswords'; Title = 'App URL'; Rule = 'Website is not http(s)'; Severity = 'Info'; Detail = "'androidapp' scheme" }
        @{ Target = 'ApplePasswords'; Title = 'Tax return'; Rule = 'Item type not supported'; Severity = 'Warning'; Detail = 'item type not supported: Document' }
        @{ Target = 'ApplePasswords'; Title = 'Bank card'; Rule = 'Item type not supported'; Severity = 'Warning'; Detail = 'Credit Card' }
        @{ Target = 'ApplePasswords'; Title = 'Deploy key'; Rule = 'Item type not supported'; Severity = 'Warning'; Detail = 'SSH Key' }
        @{ Target = 'ApplePasswords'; Title = 'Home Wi-Fi'; Rule = 'Item type not supported'; Severity = 'Warning'; Detail = 'Wireless Router' }
        @{ Target = 'ApplePasswords'; Title = 'Two codes'; Rule = 'Multiple one-time passwords'; Severity = 'Info'; Detail = '2 one-time passwords' }
        @{ Target = 'ApplePasswords'; Title = 'Client certificate'; Rule = 'Custom fields dropped'; Severity = 'Warning'; Detail = "'client.pfx'" }
        @{ Target = 'ApplePasswords'; Title = 'Legacy DSA key'; Rule = 'Item type not supported'; Severity = 'Warning'; Detail = 'SSH Key' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Near limit notes'; Rule = 'Item type not supported'; Severity = 'Error'; Detail = 'Secure Note' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Tax return'; Rule = 'Item type not supported'; Severity = 'Error'; Detail = 'not exported to CSV: Document' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Recovery codes'; Rule = 'Custom fields dropped'; Severity = 'Warning'; Detail = 'custom field' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Recovery codes'; Rule = 'File attachments dropped'; Severity = 'Warning'; Detail = 'attachment' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Recovery codes'; Rule = 'Extra websites dropped'; Severity = 'Warning'; Detail = 'CSV keeps only the primary one' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Recovery codes'; Rule = 'One-time password via CSV'; Severity = 'Info'; Detail = 'undocumented' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'No website'; Rule = 'No website URL'; Severity = 'Warning'; Detail = 'no website URL' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Two codes'; Rule = 'Multiple one-time passwords'; Severity = 'Warning'; Detail = 'CSV carries only one' }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Duplicate A'; Rule = 'Duplicate website'; Severity = 'Info'; Detail = "'dup.example.com'" }
        @{ Target = 'ApplePasswordsCsv'; Title = 'Duplicate B'; Rule = 'Duplicate website'; Severity = 'Info'; Detail = "'dup.example.com'" }
    ) {
        $match = @($script:Findings | Where-Object { $_.Target -eq $Target -and $_.Title -eq $Title -and $_.Rule -eq $Rule })
        $match.Count | Should -Be 1 -Because "$Target should flag '$Title' once for '$Rule'"
        $match[0].Severity | Should -Be $Severity
        $match[0].Detail | Should -BeLike "*$Detail*"
        $match[0].Vault | Should -Not -BeNullOrEmpty
        $match[0].ItemId | Should -Not -BeNullOrEmpty
    }

    It 'reports exactly the expected number of findings per target' {
        @($script:Findings | Where-Object Target -EQ 'Bitwarden').Count | Should -Be 10
        @($script:Findings | Where-Object Target -EQ 'ApplePasswords').Count | Should -Be 13
        @($script:Findings | Where-Object Target -EQ 'ApplePasswordsCsv').Count | Should -Be 17
    }

    It 'only suggests an attachment for values that look like base64 or PEM' {
        @($script:Findings | Where-Object { $_.Detail -like '*file attachment*' -and $_.Rule -like 'Field*' }).Title | Should -Be @('Client certificate')
    }

    It 'reports the item state on every finding' {
        @($script:Findings | Where-Object Title -EQ 'Archived login').State | Select-Object -Unique | Should -Be 'ARCHIVED'
        @($script:Findings | Where-Object Title -NE 'Archived login').State | Select-Object -Unique | Should -Be 'ACTIVE'
    }

    It 'reports nothing for items that migrate cleanly' {
        @($script:Findings | Where-Object { $_.Title -in @('Clean login', 'Shared clean') }).Count | Should -Be 0
    }

    It 'never prints or returns a secret value' {
        $everything = ($script:Host6 | ForEach-Object { if ($_.PSObject.TypeNames -contains 'DotfilesHelpers.PasswordMigrationFinding') { $_ | ConvertTo-Json -Compress } else { "$_" } }) -join "`n"
        $everything | Should -Not -Match $script:Sentinel
        $everything | Should -Not -Match 'FIXTURESECRETDONOTPRINT'
        $everything | Should -Not -Match 'nnnnnnnnnn|vvvvvvvvvv|kkkkkkkkkk|mmmmmmmmmm'
        $everything | Should -Not -Match ([regex]::Escape($script:PfxBase64.Substring(0, 40)))
    }

    It 'prints a summary with a count per target and rule' {
        $script:HostText | Should -Match 'Checked 17 item\(s\), 1 archived'
        $script:HostText | Should -Match 'Bitwarden\s+Error\s+Field too long\s+4\s+4'
        $script:HostText | Should -Match 'ApplePasswords\s+Warning\s+Item type not supported\s+6\s+6'
    }

    It 'reads each vault with one item list piped into one batched item get' {
        $gets = @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like 'item get -*' })
        $gets.Count | Should -Be 2
        foreach ($call in $gets) {
            $call.Args | Should -Contain '--format'
            $call.InputText | Should -Not -BeNullOrEmpty
            $call.InputText | Should -Not -Match $script:Sentinel
        }
    }

    It 'only runs read-only op commands' {
        foreach ($call in $script:OpCalls) {
            ($call.Args -join ' ') | Should -Match '^(--version|vault list|item list|item get -)'
        }
    }
}

Describe 'Test-PasswordMigration options and error paths' {
    BeforeEach {
        $script:OpCalls = [System.Collections.Generic.List[object]]::new()
        $script:Overrides = @{}
        Mock -ModuleName DotfilesHelpers Get-PasswordMigrationOpPath { 'op' }
        Mock -ModuleName DotfilesHelpers Invoke-PasswordMigrationNative {
            $script:OpCalls.Add([pscustomobject]@{ Args = @($ArgumentList); InputText = $InputText })
            $joined = $ArgumentList -join ' '
            foreach ($key in $script:Overrides.Keys) {
                if ($joined -like $key) { return $script:Overrides[$key] }
            }
            if ($joined -like 'item get -*') {
                $vaultId = ($InputText | ConvertFrom-Json)[0].vault.id
                $name = if ($vaultId -eq 'vaultprivate00000000000001') { 'item-get-private.json' } else { 'item-get-shared.json' }
                return [pscustomobject]@{ ExitCode = 0; StdOut = (script:Get-Fixture $name); StdErr = ''; TimedOut = $false }
            }
            script:Get-OpResponse -ArgumentList $ArgumentList
        }
    }

    It 'checks Bitwarden and ApplePasswords by default' {
        $findings = @(Test-PasswordMigration -NoSummary)
        @($findings | Select-Object -ExpandProperty Target -Unique | Sort-Object) | Should -Be @('ApplePasswords', 'Bitwarden')
    }

    It 'reads only the vaults named with -Vault' {
        $findings = @(Test-PasswordMigration -Target ApplePasswords -Vault Shared -NoSummary)
        @($findings | Select-Object -ExpandProperty Vault -Unique) | Should -Be @('Shared')
        @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like '*vaultprivate*' }).Count | Should -Be 0
    }

    It 'throws and lists the available vaults for an unknown -Vault' {
        { Test-PasswordMigration -Vault 'Nope' -NoSummary } | Should -Throw "*Vault 'Nope' was not found. Available vaults: Private, Shared*"
    }

    It 'refuses a -Vault name that matches more than one vault' {
        $vaults = '[{"id":"vaultaaaa","name":"Family"},{"id":"vaultbbbb","name":"Family"}]'
        $script:Overrides['vault list*'] = [pscustomobject]@{ ExitCode = 0; StdOut = $vaults; StdErr = ''; TimedOut = $false }
        { Test-PasswordMigration -Vault 'Family' -NoSummary } | Should -Throw "*matches 2 vaults; pass the vault id instead: vaultaaaa, vaultbbbb*"
        @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like 'item *' }).Count | Should -Be 0
    }

    It 'reads archived items by default, because Credential Exchange exports them' {
        $null = Test-PasswordMigration -Target Bitwarden -NoSummary
        $itemCalls = @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like 'item *' })
        $itemCalls.Count | Should -BeGreaterThan 0
        foreach ($call in $itemCalls) { $call.Args | Should -Contain '--include-archive' }
    }

    It 'skips archived items with -ExcludeArchive' {
        $null = Test-PasswordMigration -Target Bitwarden -ExcludeArchive -NoSummary
        foreach ($call in @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like 'item *' })) {
            $call.Args | Should -Not -Contain '--include-archive'
        }
    }

    It 'throws when item get returns fewer items than item list' {
        $script:Overrides['item get -*'] = [pscustomobject]@{ ExitCode = 0; StdOut = '{"id":"itemsharedclean00000000001","title":"Shared clean","category":"LOGIN","vault":{"id":"vaultshared000000000000002","name":"Shared"}}'; StdErr = ''; TimedOut = $false }
        { Test-PasswordMigration -Vault Shared -NoSummary } | Should -Throw '*returned 1 of 2 item(s)*'
    }

    It 'throws on an op 1.x CLI' {
        $script:Overrides['--version'] = [pscustomobject]@{ ExitCode = 0; StdOut = '1.12.4'; StdErr = ''; TimedOut = $false }
        { Test-PasswordMigration -NoSummary } | Should -Throw '*too old*'
    }

    It 'stops at the first failing op call with its error and a hint' {
        $script:Overrides['vault list*'] = [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '[ERROR] authorization timeout'; TimedOut = $false }
        { Test-PasswordMigration -NoSummary } | Should -Throw '*Listing vaults*failed*approval timed out*'
        @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like 'item *' }).Count | Should -Be 0
    }

    It 'throws without echoing secrets when item get returns invalid JSON' {
        $script:Overrides['item get -*'] = [pscustomobject]@{ ExitCode = 0; StdOut = '{"password":"FIXTURE-SECRET-DO-NOT-PRINT"'; StdErr = ''; TimedOut = $false }
        $message = try { Test-PasswordMigration -Vault Shared -NoSummary; 'no error' } catch { $_.Exception.Message }
        $message | Should -Match 'truncated JSON'
        $message | Should -Not -Match $script:Sentinel
    }

    It 'skips item get for an empty vault' {
        $script:Overrides['item list --vault vaultshared*'] = [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = ''; TimedOut = $false }
        $findings = @(Test-PasswordMigration -Vault Shared -NoSummary)
        $findings.Count | Should -Be 0
        @($script:OpCalls | Where-Object { ($_.Args -join ' ') -like 'item get*' }).Count | Should -Be 0
    }
}

Describe 'Get-PasswordMigrationFinding edge cases' {
    It 'formats numbers the same way under a nl-NL culture' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Culture'; category = 'SECURE_NOTE'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'notesPlain'; type = 'STRING'; purpose = 'NOTES'; label = 'notesPlain'; value = 'n' * 8912 })
        }
        $previous = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('nl-NL')
            $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        }
        finally {
            [System.Globalization.CultureInfo]::CurrentCulture = $previous
        }
        $findings[0].Detail | Should -Be 'notes 8,912 bytes > 7,439 (limit 10,000 encrypted chars)'
    }

    It 'measures a one-time password as the otpauth URI Bitwarden stores (<Case>)' -ForEach @(
        # 680 Base32 chars fit the 687-byte limit raw, but not inside Bitwarden's URI.
        @{ Case = 'raw secret'; Value = ('A' * 680); Expected = 702 }
        @{ Case = 'full URI'; Value = 'otpauth://totp/ACME%20Co:jane@example.com?secret=JBSWY3DPEHPK3PXP&issuer=ACME%20Co&period=60&digits=8&algorithm=SHA256'; Expected = 122 }
        @{ Case = 'defaults dropped'; Value = 'otpauth://totp/jane?secret=JBSW%20Y3DP&period=30&digits=6&algorithm=SHA1'; Expected = 35 }
        @{ Case = 'last repeated parameter'; Value = ('otpauth://totp/jane?secret=JBSWY3DPEHPK3PXP&issuer=a&issuer=' + ('i' * 330)); Expected = 712 }
        @{ Case = 'accountless'; Value = ('otpauth://totp?secret=JBSWY3DPEHPK3PXP&issuer=' + ('i' * 641)); Expected = 687 }
        @{ Case = 'fragment ignored'; Value = ('otpauth://totp/jane?secret=JBSWY3DPEHPK3PXP&issuer=a#' + ('i' * 330)); Expected = 54 }
        @{ Case = 'steam'; Value = 'steam://ABCDEFGH'; Expected = 16 }
    ) {
        $shape = InModuleScope DotfilesHelpers -Parameters @{ Value = $Value } { ConvertTo-BitwardenTotpShape -Value $Value }
        $shape.Length | Should -Be $Expected
        $shape | Should -Not -Match 'JBSW|ABCDEFGH'
    }

    It 'flags a 680-character TOTP secret that only overflows as a URI' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Long TOTP'; category = 'LOGIN'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'otp'; type = 'OTP'; label = 'one-time password'; value = 'A' * 680 })
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Detail | Should -Be @('one-time password (as otpauth URI) 702 bytes > 687 (limit 1,000 encrypted chars)')
    }

    It 'applies the Identity limit to a <Category> number' -ForEach @(
        @{ Category = 'PASSPORT' }
        @{ Category = 'DRIVER_LICENSE' }
        @{ Category = 'SOCIAL_SECURITY_NUMBER' }
    ) {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Document'; category = $Category; vault = [pscustomobject]@{ name = 'Private' }
            fields = @(
                [pscustomobject]@{ id = 'number'; type = 'STRING'; label = 'number'; value = 'n' * 700 }
                [pscustomobject]@{ id = 'remarks'; type = 'STRING'; label = 'remarks'; value = 'r' * 700 }
            )
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Detail | Should -Be @("identity field 'number' 700 bytes > 687 (limit 1,000 encrypted chars)")
    }

    It 'measures a document full name per part, as Bitwarden splits it' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Passport'; category = 'PASSPORT'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'fullname'; type = 'STRING'; label = 'full name'; value = ('a' * 350) + ' ' + ('b' * 350) })
        }
        @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden }).Count | Should -Be 0

        $item.fields[0].value = ('a' * 10) + ' ' + ('b' * 350) + ' ' + ('c' * 350)
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Detail | Should -Be @("identity field 'full name' (longest name part) 701 bytes > 687 (limit 1,000 encrypted chars)")
    }

    It 'reports an unconvertible SSH key with notes as a dropped key, not a skipped item' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'DSA with notes'; category = 'SSH_KEY'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @(
                [pscustomobject]@{ id = 'private_key'; type = 'SSHKEY'; label = 'private key'; value = 'key' }
                [pscustomobject]@{ id = 'public_key'; type = 'STRING'; label = 'public key'; value = 'ssh-dss AAAA' }
                [pscustomobject]@{ id = 'notesPlain'; type = 'STRING'; purpose = 'NOTES'; label = 'notesPlain'; value = 'server list' }
            )
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Rule | Should -Be @('SSH key dropped')
        $findings[0].Severity | Should -Be 'Warning'
    }

    It 'applies the TOTP limit to the first one-time password on any item type' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Note with code'; category = 'SECURE_NOTE'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'otp'; type = 'OTP'; label = 'code'; value = 'A' * 680 })
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Detail | Should -Be @('one-time password (as otpauth URI) 702 bytes > 687 (limit 1,000 encrypted chars)')
    }

    It 'treats an unsectioned custom Identity field as a custom field' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Me'; category = 'IDENTITY'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @(
                [pscustomobject]@{ id = 'c1'; type = 'STRING'; label = 'bio'; value = 'b' * 700 }
                [pscustomobject]@{ id = 'c2'; type = 'STRING'; label = ('l' * 700); value = 'short' }
            )
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Count | Should -Be 1
        $findings[0].Detail | Should -BeLike 'field name * 700 bytes > 687*'
    }
    It 'measures UTF-8 bytes, not characters' {
        # 3,720 two-byte characters = 7,440 bytes, one over the notes limit.
        $item = [pscustomobject]@{
            id = 'x'; title = 'Accents'; category = 'SECURE_NOTE'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'notesPlain'; type = 'STRING'; purpose = 'NOTES'; label = 'notesPlain'; value = ([string][char]0xE9) * 3720 })
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Count | Should -Be 1
        $findings[0].Detail | Should -BeLike 'notes 7,440 bytes > 7,439*'
    }

    It 'applies the 1,000-char limits to the title, username, card and identity fields' {
        $long = 'x' * 700
        $item = [pscustomobject]@{
            id = 'x'; title = $long; category = 'LOGIN'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'username'; type = 'STRING'; purpose = 'USERNAME'; label = 'username'; value = $long })
        }
        $card = [pscustomobject]@{
            id = 'y'; title = 'Card'; category = 'CREDIT_CARD'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'cardholder'; type = 'STRING'; label = 'cardholder name'; value = $long })
        }
        $identity = [pscustomobject]@{
            id = 'z'; title = 'Me'; category = 'IDENTITY'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'address'; type = 'ADDRESS'; label = 'address'; section = [pscustomobject]@{ id = 'address' }; value = $long })
        }
        $details = InModuleScope DotfilesHelpers -Parameters @{ Items = @($item, $card, $identity) } {
            foreach ($i in $Items) { Get-PasswordMigrationFinding -Item $i -Target Bitwarden }
        } | Select-Object -ExpandProperty Detail
        $details | Should -Contain 'name 700 bytes > 687 (limit 1,000 encrypted chars)'
        $details | Should -Contain 'username 700 bytes > 687 (limit 1,000 encrypted chars)'
        $details | Should -Contain "card field 'cardholder name' 700 bytes > 687 (limit 1,000 encrypted chars)"
        $details | Should -Contain "identity field 'address' 700 bytes > 687 (limit 1,000 encrypted chars)"
    }

    It 'flags a custom field whose label is over the field-name limit' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Label'; category = 'LOGIN'; vault = [pscustomobject]@{ name = 'Private' }
            fields = @([pscustomobject]@{ id = 'c1'; type = 'STRING'; label = ('l' * 700); value = 'short' })
        }
        $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target Bitwarden })
        $findings.Count | Should -Be 1
        $findings[0].Detail | Should -BeLike 'field name * 700 bytes > 687*'
    }

    It 'does not let a valid secondary website hide an empty primary' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Empty primary'; category = 'LOGIN'; vault = [pscustomobject]@{ name = 'Private' }
            urls = @(
                [pscustomobject]@{ primary = $true; href = '' }
                [pscustomobject]@{ href = 'https://secondary.example.com' }
                [pscustomobject]@{ href = ' ' }
            )
            fields = @()
        }
        foreach ($target in 'ApplePasswords', 'ApplePasswordsCsv') {
            $findings = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item; Target = $target } { Get-PasswordMigrationFinding -Item $Item -Target $Target })
            @($findings | Where-Object Rule -EQ 'No website URL').Detail | Should -BeLike 'primary website is empty*' -Because $target
            @($findings | Where-Object Rule -EQ 'Website is not http(s)').Detail | Should -Be @('empty website entry; test it after the import') -Because $target
        }
        InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationWebsiteHost -Item $Item } | Should -BeNullOrEmpty
    }

    It 'flags a passkey for the CSV route when op exposes one' {
        $item = [pscustomobject]@{
            id = 'x'; title = 'Passkey login'; category = 'LOGIN'; vault = [pscustomobject]@{ name = 'Private' }
            urls = @([pscustomobject]@{ primary = $true; href = 'https://passkey.example.com' })
            fields = @([pscustomobject]@{ id = 'passkey'; type = 'PASSKEY'; label = 'passkey' })
        }
        $csv = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target ApplePasswordsCsv })
        $csv.Rule | Should -Be @('Passkey not transferred')
        $cxp = @(InModuleScope DotfilesHelpers -Parameters @{ Item = $item } { Get-PasswordMigrationFinding -Item $Item -Target ApplePasswords })
        $cxp.Count | Should -Be 0
    }
}
