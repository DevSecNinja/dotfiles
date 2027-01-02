#Requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Mock parameter blocks mirror the real signatures; not every mock uses every parameter.')]
param()
<#
.SYNOPSIS
    Pester tests for Compare-PasswordMigration (1Password -> Bitwarden
    post-import comparison).

.DESCRIPTION
    Neither op nor bw is run. Invoke-PasswordComparisonNative is mocked with
    fixture JSON shaped like `op item list`, `op item get -`, `bw status`,
    `bw list items` and `bw list folders` output
    (tests/powershell/fixtures/password-comparison). The fixtures hold no
    real vault data; every secret-looking value contains SENTINEL, which must
    never appear in any output.

    The process wrapper itself is exercised against the running PowerShell
    executable, so stdin/stdout/stderr, exit codes and the timeout are real.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $modulePath = Join-Path $script:RepoRoot 'home/dot_config/powershell/modules/DotfilesHelpers'
    Get-Module DotfilesHelpers -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force -DisableNameChecking

    $script:FixtureDir = Join-Path $PSScriptRoot 'fixtures/password-comparison'
    $script:SecretPatterns = @('SENTINEL', 'JBSWY3DP', 'GEZDGNBV', 'MFRGGZDF', 'fixture@example.com')

    function script:Get-Fixture {
        param([string]$Name)
        return [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))
    }

    # `op item get -` output per item id, as op prints it: one JSON object each.
    $script:OpItemJson = @{}
    $documents = InModuleScope DotfilesHelpers -Parameters @{ Text = (script:Get-Fixture 'op-item-get.json') } {
        param($Text)
        Split-PasswordComparisonJsonStream -Text $Text
    }
    foreach ($document in $documents) {
        $script:OpItemJson[(ConvertFrom-Json -InputObject $document).id] = $document
    }

    function script:New-CliResult {
        param([string]$StdOut = '', [string]$StdErr = '', [int]$ExitCode = 0, [switch]$TimedOut)
        [pscustomobject]@{ ExitCode = $ExitCode; StdOut = $StdOut; StdErr = $StdErr; TimedOut = [bool]$TimedOut }
    }

    # Routes a mocked op/bw call to a canned result, based on its arguments.
    # $script:Overrides maps a wildcard of "<tool> <args>" to a result or a
    # scriptblock that receives the stdin text.
    function script:Get-CliResponse {
        param([string]$FilePath, [string[]]$ArgumentList, [string]$InputText)

        $tool = if ($FilePath -eq 'fake-op') { 'op' } else { 'bw' }
        $joined = "$tool $($ArgumentList -join ' ')"
        $script:Calls.Add([pscustomobject]@{ Command = $joined; InputText = $InputText })
        foreach ($key in $script:Overrides.Keys) {
            if ($joined -like $key) {
                $response = $script:Overrides[$key]
                if ($response -is [scriptblock]) { return & $response $InputText }
                return $response
            }
        }
        switch ($joined) {
            'op --version' { return script:New-CliResult -StdOut "2.32.0`n" }
            'op item list --include-archive --format json' { return script:New-CliResult -StdOut (script:Get-Fixture 'op-item-list.json') }
            'op item get - --include-archive --format json' {
                $ids = @(ConvertFrom-Json -InputObject $InputText | ForEach-Object { $_.id })
                return script:New-CliResult -StdOut ((@($ids | ForEach-Object { $script:OpItemJson[$_] })) -join "`n")
            }
            'bw status --nointeraction' { return script:New-CliResult -StdOut (script:Get-Fixture 'bw-status.json') }
            'bw sync --nointeraction' { return script:New-CliResult -StdOut 'Syncing complete.' }
            'bw list items --nointeraction' { return script:New-CliResult -StdOut (script:Get-Fixture 'bw-items.json') }
            'bw list items --archived --nointeraction' { return script:New-CliResult -StdOut (script:Get-Fixture 'bw-items-archived.json') }
            'bw list folders --nointeraction' { return script:New-CliResult -StdOut (script:Get-Fixture 'bw-folders.json') }
        }
        throw "Unexpected CLI call in test: $joined"
    }

    function script:Reset-CliMock {
        $script:Calls = New-Object System.Collections.Generic.List[object]
        $script:Overrides = [ordered]@{}
        Mock -ModuleName DotfilesHelpers Get-PasswordComparisonCliPath { if ($Tool -eq 'op') { 'fake-op' } else { 'fake-bw' } }
        Mock -ModuleName DotfilesHelpers Invoke-PasswordComparisonNative { script:Get-CliResponse -FilePath $FilePath -ArgumentList $ArgumentList -InputText $InputText }
    }

    $script:SavedSession = $env:BW_SESSION
}

AfterAll {
    $env:BW_SESSION = $script:SavedSession
}

Describe 'Compare-PasswordMigration is exported' {
    It 'is listed in the module manifest' {
        $manifest = Import-PowerShellDataFile -Path (Join-Path $script:RepoRoot 'home/dot_config/powershell/modules/DotfilesHelpers/DotfilesHelpers.psd1')
        $manifest.FunctionsToExport | Should -Contain 'Compare-PasswordMigration'
    }
}

Describe 'Compare-PasswordMigration findings' {
    BeforeAll {
        script:Reset-CliMock
        $env:BW_SESSION = 'fixture-session'
        $output = @(Compare-PasswordMigration -BatchSize 10 -WarningAction Stop 6>&1)
        $script:Findings = @($output | Where-Object { $_.PSObject.TypeNames -contains 'DotfilesHelpers.PasswordComparisonFinding' })
        $script:HostText = (@($output | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData }) -join "`n")
        $script:ItemRows = @($script:Findings | Where-Object { $_.Finding -ne 'FolderMapping' })
    }

    It 'reports exactly the expected findings for <Title>' -ForEach @(
        @{ Title = 'Clean Login'; Expected = @() }
        @{ Title = 'Missing Login'; Expected = @('MissingItem') }
        @{ Title = 'Password Drift'; Expected = @('PasswordDiffers') }
        @{ Title = 'User Drift'; Expected = @('UsernameDiffers') }
        @{ Title = 'Totp Kept'; Expected = @() }
        @{ Title = 'Totp Lost'; Expected = @('TotpMissing') }
        @{ Title = 'Totp Drift'; Expected = @('TotpDiffers') }
        @{ Title = 'Notes Drift'; Expected = @('NotesDiffer') }
        @{ Title = 'Notes Extended'; Expected = @('NotesDiffer') }
        @{ Title = 'Multi URL'; Expected = @('UrlsMissing') }
        @{ Title = 'Custom Fields'; Expected = @('FieldMissing', 'FieldValueDiffers', 'NotesDiffer', 'SectionsFlattened') }
        @{ Title = 'Passkey Login'; Expected = @('PasskeyMissing') }
        @{ Title = 'Passkey Kept'; Expected = @() }
        @{ Title = 'Tax return'; Expected = @('AttachmentsMissing', 'TypeMapped') }
        @{ Title = 'Bank card'; Expected = @() }
        @{ Title = 'Card As Note'; Expected = @('NotesDiffer', 'TypeMapped') }
        @{ Title = 'Old Archived'; Expected = @('ArchiveStateDiffers') }
        @{ Title = 'Archived Kept'; Expected = @() }
        @{ Title = 'Tagged'; Expected = @('TagsLost') }
        @{ Title = 'Duplicate'; Expected = @('AmbiguousMatch', 'AmbiguousMatch') }
        @{ Title = 'Home Wi-Fi'; Expected = @('TypeMapped') }
        @{ Title = 'Me'; Expected = @('SectionsFlattened') }
        @{ Title = 'Deploy key'; Expected = @() }
        @{ Title = 'Bitwarden Only'; Expected = @('UnmatchedBitwardenItem') }
    ) {
        $actual = @($script:ItemRows | Where-Object { $_.Title -eq $Title } | ForEach-Object { $_.Finding } | Sort-Object)
        ($actual -join ',') | Should -Be ((@($Expected | Sort-Object)) -join ',')
    }

    It 'gives <Title> / <Finding> severity <Severity> and a detail matching <Pattern>' -ForEach @(
        @{ Title = 'Missing Login'; Finding = 'MissingItem'; Severity = 'Error'; Pattern = 'no Bitwarden item' }
        @{ Title = 'Password Drift'; Finding = 'PasswordDiffers'; Severity = 'Error'; Pattern = '^password differs$' }
        @{ Title = 'User Drift'; Finding = 'UsernameDiffers'; Severity = 'Error'; Pattern = '^username differs$' }
        @{ Title = 'Totp Lost'; Finding = 'TotpMissing'; Severity = 'Error'; Pattern = 'missing in Bitwarden' }
        @{ Title = 'Totp Drift'; Finding = 'TotpDiffers'; Severity = 'Error'; Pattern = 'differs' }
        @{ Title = 'Notes Drift'; Finding = 'NotesDiffer'; Severity = 'Warning'; Pattern = '^notes differ$' }
        @{ Title = 'Notes Extended'; Finding = 'NotesDiffer'; Severity = 'Info'; Pattern = 'plus extra lines' }
        @{ Title = 'Multi URL'; Finding = 'UrlsMissing'; Severity = 'Warning'; Pattern = '^1 of 2 URL\(s\) missing: b\.example\.org$' }
        @{ Title = 'Custom Fields'; Finding = 'FieldMissing'; Severity = 'Warning'; Pattern = '^1 field\(s\) missing: Security > question$' }
        @{ Title = 'Custom Fields'; Finding = 'FieldValueDiffers'; Severity = 'Warning'; Pattern = '^1 field value\(s\) differ: Security > recovery email$' }
        @{ Title = 'Custom Fields'; Finding = 'SectionsFlattened'; Severity = 'Info'; Pattern = ': Security$' }
        @{ Title = 'Custom Fields'; Finding = 'NotesDiffer'; Severity = 'Info'; Pattern = '1Password has none' }
        @{ Title = 'Passkey Login'; Finding = 'PasskeyMissing'; Severity = 'Error'; Pattern = 'passkey missing' }
        @{ Title = 'Tax return'; Finding = 'AttachmentsMissing'; Severity = 'Warning'; Pattern = '^1 of 1 file\(s\) not transferred$' }
        @{ Title = 'Tax return'; Finding = 'TypeMapped'; Severity = 'Info'; Pattern = '^Document has no Bitwarden equivalent; imported as SecureNote$' }
        @{ Title = 'Card As Note'; Finding = 'TypeMapped'; Severity = 'Warning'; Pattern = '^Credit Card became SecureNote; expected Card$' }
        @{ Title = 'Old Archived'; Finding = 'ArchiveStateDiffers'; Severity = 'Warning'; Pattern = 'archived in 1Password, active in Bitwarden' }
        @{ Title = 'Tagged'; Finding = 'TagsLost'; Severity = 'Info'; Pattern = '^2 tag\(s\)' }
        @{ Title = 'Home Wi-Fi'; Finding = 'TypeMapped'; Severity = 'Info'; Pattern = 'Wireless Router has no Bitwarden equivalent' }
        @{ Title = 'Me'; Finding = 'SectionsFlattened'; Severity = 'Info'; Pattern = ': Identification$' }
        @{ Title = 'Bitwarden Only'; Finding = 'UnmatchedBitwardenItem'; Severity = 'Info'; Pattern = 'no 1Password item' }
    ) {
        $row = @($script:ItemRows | Where-Object { $_.Title -eq $Title -and $_.Finding -eq $Finding })
        $row.Count | Should -Be 1
        $row[0].Severity | Should -Be $Severity
        $row[0].Detail | Should -Match $Pattern
    }

    It 'pairs duplicate titles by best value overlap and flags them as ambiguous' {
        $rows = @($script:ItemRows | Where-Object { $_.Title -eq 'Duplicate' })
        ($rows | Where-Object OnePasswordId -eq 'opdup1').BitwardenId | Should -Be 'bwdup-b'
        ($rows | Where-Object OnePasswordId -eq 'opdup2').BitwardenId | Should -Be 'bwdup-a'
        $rows | ForEach-Object { $_.Detail | Should -Match '^2 1Password and 2 Bitwarden item\(s\) share this title\+username\+host' }
    }

    It 'matches on title alone when the username differs' {
        ($script:ItemRows | Where-Object Title -eq 'User Drift').MatchedBy | Should -Be 'title'
        ($script:ItemRows | Where-Object Title -eq 'Password Drift').MatchedBy | Should -Be 'title+username+host'
    }

    It 'fills the 1Password and Bitwarden columns of a row' {
        $row = $script:ItemRows | Where-Object { $_.Title -eq 'Old Archived' }
        $row.Vault | Should -Be 'Private'
        $row.State | Should -Be 'ARCHIVED'
        $row.Category | Should -Be 'Login'
        $row.BitwardenType | Should -Be 'Login'
        $row.BitwardenFolder | Should -Be 'Private'
        $row.OnePasswordId | Should -Be 'oparchived'
        $row.BitwardenId | Should -Be 'bwarchived'
        @($script:ItemRows | Where-Object Title -eq 'Card As Note')[0].Category | Should -Be 'Credit Card'
    }

    It 'adds one FolderMapping row per vault and folder pair' {
        $rows = @($script:Findings | Where-Object Finding -eq 'FolderMapping' | Sort-Object Vault)
        $rows.Count | Should -Be 2
        $rows[0].Vault | Should -Be 'Private'
        $rows[0].BitwardenFolder | Should -Be 'Private'
        $rows[0].Detail | Should -Be "22 item(s) from vault 'Private' are in Bitwarden folder 'Private'"
        $rows[1].Vault | Should -Be 'Shared'
        $rows[1].BitwardenFolder | Should -Be '(none)'
    }

    It 'sorts errors first' {
        $order = @{ Error = 0; Warning = 1; Info = 2 }
        $ranks = @($script:Findings | ForEach-Object { $order[$_.Severity] })
        ($ranks -join ',') | Should -Be ((@($ranks | Sort-Object)) -join ',')
    }

    It 'prints the server, counts and a summary per finding type' {
        $script:HostText | Should -Match 'Bitwarden server: https://vault\.example\.com'
        $script:HostText | Should -Match '1Password: 24 item\(s\), 2 archived\. Bitwarden: 24 item\(s\), 1 archived, 1 with a passkey\.'
        $script:HostText | Should -Match 'Matched 23: 22 on title\+username\+host, 1 on title only\. Missing in Bitwarden: 1\. Bitwarden-only: 1\.'
        $script:HostText | Should -Match 'Error\s+MissingItem\s+1'
        $script:HostText | Should -Match 'Warning\s+AmbiguousMatch\s+2'
    }

    It 'never outputs a secret value' {
        $everything = ($script:Findings | Format-List * | Out-String -Width 4096) + $script:HostText
        foreach ($pattern in $script:SecretPatterns) {
            $everything | Should -Not -Match ([regex]::Escape($pattern))
        }
    }

    It 'only runs read-only op and bw commands, Bitwarden first' {
        $allowed = @(
            'bw status --nointeraction'
            'bw sync --nointeraction'
            'bw list items --nointeraction'
            'bw list items --archived --nointeraction'
            'bw list folders --nointeraction'
            'op --version'
            'op item list --include-archive --format json'
            'op item get - --include-archive --format json'
        )
        $script:Calls | ForEach-Object { $_.Command | Should -BeIn $allowed }
        $script:Calls[0].Command | Should -Be 'bw status --nointeraction'
        $firstOp = [array]::IndexOf(@($script:Calls | ForEach-Object Command), 'op --version')
        @($script:Calls | Select-Object -First $firstOp | Where-Object { $_.Command -like 'op *' }).Count | Should -Be 0
    }

    It 'reads 1Password in batches of -BatchSize through op item get -' {
        $gets = @($script:Calls | Where-Object Command -eq 'op item get - --include-archive --format json')
        $gets.Count | Should -Be 3
        $gets | ForEach-Object { $_.InputText | Should -Not -Match 'SENTINEL' }
    }
}

Describe 'Compare-PasswordMigration error paths' {
    BeforeEach {
        script:Reset-CliMock
        $env:BW_SESSION = 'fixture-session'
    }

    It 'stops before any CLI call when BW_SESSION is not set' {
        $env:BW_SESSION = ''
        { Compare-PasswordMigration -NoSummary } | Should -Throw '*BW_SESSION is not set*'
        $script:Calls.Count | Should -Be 0
    }

    It 'reports a <Status> Bitwarden session before asking 1Password' -ForEach @(
        @{ Status = 'locked'; Message = '*locked: BW_SESSION is expired or wrong*' }
        @{ Status = 'unauthenticated'; Message = '*not logged in*' }
    ) {
        $script:Overrides['bw status*'] = script:New-CliResult -StdOut ('{"serverUrl":"https://vault.example.com","status":"' + $Status + '"}')
        { Compare-PasswordMigration -NoSummary } | Should -Throw $Message
        @($script:Calls | Where-Object { $_.Command -like 'op *' }).Count | Should -Be 0
    }

    It 'explains a bw failure: <Stderr>' -ForEach @(
        @{ Call = 'bw list items --nointeraction'; Stderr = 'Vault is locked.'; Message = '*bw exit code 1*Vault is locked.*BW_SESSION is expired or wrong*' }
        @{ Call = 'bw sync*'; Stderr = 'request to https://vault.example.com failed, reason: connect ECONNREFUSED'; Message = '*Syncing Bitwarden*could not be reached*' }
        @{ Call = 'bw status*'; Stderr = 'You are not logged in.'; Message = '*bw login*' }
    ) {
        $script:Overrides[$Call] = script:New-CliResult -ExitCode 1 -StdErr $Stderr
        { Compare-PasswordMigration -NoSummary } | Should -Throw $Message
    }

    It 'refuses a bw configured for another server' {
        { Compare-PasswordMigration -ServerUrl 'https://vault.other.example' -NoSummary } | Should -Throw "*configured for 'https://vault.example.com'*"
    }

    It 'refuses a server whose URL only starts with the expected one' {
        $script:Overrides['bw status*'] = script:New-CliResult -StdOut '{"serverUrl":"https://vault.example.com.other.example","status":"unlocked"}'
        { Compare-PasswordMigration -ServerUrl 'https://vault.example.com' -NoSummary } | Should -Throw "*configured for 'https://vault.example.com.other.example'*"
    }

    It 'accepts the configured server' {
        { Compare-PasswordMigration -ServerUrl 'https://vault.example.com/' -NoSummary } | Should -Not -Throw
    }

    It 'warns and continues when bw cannot list archived items' {
        $script:Overrides['bw list items --archived*'] = script:New-CliResult -ExitCode 1 -StdErr "error: unknown option '--archived'"
        $result = @(Compare-PasswordMigration -NoSummary -WarningVariable warnings -WarningAction SilentlyContinue)
        $warnings | Should -Match 'cannot list archived items'
        ($result | Where-Object Title -eq 'Archived Kept').Finding | Should -Be 'MissingItem'
    }

    It 'does not double-count items when bw ignores --archived' {
        $script:Overrides['bw list items --archived*'] = script:New-CliResult -StdOut (script:Get-Fixture 'bw-items.json')
        $result = @(Compare-PasswordMigration -NoSummary)
        @($result | Where-Object Finding -eq 'UnmatchedBitwardenItem').Count | Should -Be 1
        @($result | Where-Object Finding -eq 'ArchiveStateDiffers').Count | Should -Be 1
    }

    It 'rejects a bw item without an id' {
        $script:Overrides['bw list items --nointeraction'] = script:New-CliResult -StdOut '[{"object":"item","type":1,"name":"x"}]'
        { Compare-PasswordMigration -NoSummary } | Should -Throw '*without an id, type or name*'
    }

    It 'explains an op failure: <Stderr>' -ForEach @(
        @{ Stderr = '[ERROR] 2027/01/01 12:00:00 authorization timeout'; Message = '*approval timed out*' }
        @{ Stderr = '[ERROR] 2027/01/01 12:00:00 authorization prompt dismissed, please try again'; Message = '*prompt was dismissed*' }
        @{ Stderr = '[ERROR] 2027/01/01 12:00:00 You are not currently signed in.'; Message = '*Integrate with 1Password CLI*' }
    ) {
        $script:Overrides['op item list*'] = script:New-CliResult -ExitCode 1 -StdErr $Stderr -StdOut '{"value":"SENTINEL-stdout"}'
        $caught = $null
        try { Compare-PasswordMigration -NoSummary } catch { $caught = $_.Exception.Message }
        $caught | Should -BeLike $Message
        $caught | Should -Not -Match 'SENTINEL'
    }

    It 'reports an op timeout' {
        $script:Overrides['op item get*'] = script:New-CliResult -TimedOut -ExitCode -1
        { Compare-PasswordMigration -NoSummary } | Should -Throw '*did not finish within 600 seconds*approve*'
    }

    It 'rejects op 1.x' {
        $script:Overrides['op --version'] = script:New-CliResult -StdOut "1.12.4`n"
        { Compare-PasswordMigration -NoSummary } | Should -Throw '*too old*'
    }

    It 'stops when op item get returns fewer items than listed' {
        $script:Overrides['op item get*'] = {
            param($InputText)
            script:New-CliResult -StdOut $script:OpItemJson['opclean']
        }
        { Compare-PasswordMigration -NoSummary } | Should -Throw '*missing*'
    }

    It 'stops when op item list is empty' {
        $script:Overrides['op item list*'] = script:New-CliResult -StdOut '[]'
        { Compare-PasswordMigration -NoSummary } | Should -Throw '*no items*'
    }

    It 'does not echo invalid JSON in the error' {
        $script:Overrides['op item get*'] = script:New-CliResult -StdOut '{"id":"x","password":"SENTINEL-bad" ]'
        $caught = $null
        try { Compare-PasswordMigration -NoSummary } catch { $caught = $_.Exception.Message }
        $caught | Should -Match 'not valid JSON'
        $caught | Should -Not -Match 'SENTINEL'
    }
}

Describe 'Password comparison of a single pair' {
    BeforeAll {
        # Compare one 1Password item with one Bitwarden item, both given as JSON.
        function script:Get-PairFinding {
            param([string]$OpJson, [string]$BwJson)
            InModuleScope DotfilesHelpers -Parameters @{ OpJson = $OpJson; BwJson = $BwJson } {
                param($OpJson, $BwJson)
                $pair = [pscustomobject]@{
                    OnePassword        = ConvertTo-OnePasswordComparisonDigest -Item (ConvertFrom-Json -InputObject $OpJson)
                    Bitwarden          = ConvertTo-BitwardenComparisonDigest -Item (ConvertFrom-Json -InputObject $BwJson)
                    MatchedBy          = 'title'
                    OnePasswordSharing = 1
                    BitwardenSharing   = 1
                }
                Get-PasswordComparisonPairFinding -Pair $pair
            }
        }
    }

    It 'finds a comma-separated field value written to a notes line' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SECURE_NOTE","fields":[{"id":"f","type":"STRING","label":"contacts","value":"SENTINEL-a@example.com,SENTINEL-b@example.com"}]}'
        $bw = '{"id":"b","type":2,"name":"T","notes":"contacts: SENTINEL-a@example.com,SENTINEL-b@example.com"}'
        @(script:Get-PairFinding $op $bw | Where-Object Finding -in 'FieldMissing', 'FieldValueDiffers').Count | Should -Be 0
    }

    It 'reports swapped values in same-label fields of different sections' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SECURE_NOTE","sections":[{"id":"w","label":"Work"},{"id":"h","label":"Home"}],"fields":[{"id":"f1","section":{"id":"w"},"type":"CONCEALED","label":"PIN","value":"SENTINEL-work"},{"id":"f2","section":{"id":"h"},"type":"CONCEALED","label":"PIN","value":"SENTINEL-home"}]}'
        $bw = '{"id":"b","type":2,"name":"T","fields":[{"name":"Work: PIN","value":"SENTINEL-home","type":1},{"name":"Home: PIN","value":"SENTINEL-work","type":1}]}'
        $row = @(script:Get-PairFinding $op $bw | Where-Object Finding -eq 'FieldValueDiffers')
        $row.Count | Should -Be 1
        $row[0].Detail | Should -Be '2 field value(s) differ: Work > PIN, Home > PIN'
    }

    It 'does not treat secrets that differ only in case, spaces or dashes as equal' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"API_CREDENTIAL","fields":[{"id":"credential","type":"CONCEALED","label":"credential","value":"SENTINEL-Ab c-123"}]}'
        $bw = '{"id":"b","type":2,"name":"T","fields":[{"name":"credential","value":"sentinelabc123","type":1}]}'
        @(script:Get-PairFinding $op $bw | Where-Object Finding -eq 'FieldValueDiffers').Count | Should -Be 1
    }

    It 'reports notes that lost a repeated line' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SECURE_NOTE","fields":[{"id":"notesPlain","type":"STRING","purpose":"NOTES","label":"notesPlain","value":"SENTINEL-A\nSENTINEL-B\nSENTINEL-A"}]}'
        $bw = '{"id":"b","type":2,"name":"T","notes":"SENTINEL-A\nSENTINEL-B"}'
        $row = @(script:Get-PairFinding $op $bw | Where-Object Finding -eq 'NotesDiffer')
        $row.Count | Should -Be 1
        $row[0].Severity | Should -Be 'Warning'
        $row[0].Detail | Should -Be 'notes differ'
    }

    It 'compares SSH keys by public key: <Case>' -ForEach @(
        @{ Case = 'different key'; BwPublic = 'ssh-ed25519 AAAATWO'; Expected = 1 }
        @{ Case = 'same key, other comment'; BwPublic = 'ssh-ed25519 AAAAONE other@host'; Expected = 0 }
    ) {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SSH_KEY","fields":[{"id":"private_key","type":"SSHKEY","label":"private key","value":"SENTINEL-one"},{"id":"public_key","type":"STRING","label":"public key","value":"ssh-ed25519 AAAAONE me@host"}]}'
        $bw = '{"id":"b","type":5,"name":"T","sshKey":{"privateKey":"SENTINEL-two","publicKey":"' + $BwPublic + '","keyFingerprint":"fp"}}'
        $rows = @(script:Get-PairFinding $op $bw | Where-Object Finding -eq 'FieldValueDiffers')
        $rows.Count | Should -Be $Expected
        if ($Expected) { $rows[0].Detail | Should -Be '1 field value(s) differ: private key' }
    }

    It 'does not accept a scalar value that is only part of a comma-separated Bitwarden value' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SECURE_NOTE","fields":[{"id":"f","type":"CONCEALED","label":"secret","value":"SENTINEL-alpha"}]}'
        $bw = '{"id":"b","type":2,"name":"T","fields":[{"name":"renamed","value":"SENTINEL-alpha,SENTINEL-corrupt","type":1}],"notes":"SENTINEL-alpha, SENTINEL-other"}'
        @(script:Get-PairFinding $op $bw | Where-Object Finding -eq 'FieldMissing').Count | Should -Be 1
    }

    It 'ignores a linked Bitwarden field that shares a label with a 1Password field' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"LOGIN","fields":[{"id":"f","type":"STRING","label":"user","value":"SENTINEL-u"}]}'
        $bw = '{"id":"b","type":1,"name":"T","login":{"username":"SENTINEL-u","password":null,"uris":[]},"fields":[{"name":"user","value":null,"type":3,"linkedId":100}]}'
        @(script:Get-PairFinding $op $bw | Where-Object Finding -in 'FieldMissing', 'FieldValueDiffers').Count | Should -Be 0
    }

    It 'finds a section-qualified field written to a notes line' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SECURE_NOTE","sections":[{"id":"s","label":"Security"}],"fields":[{"id":"f","section":{"id":"s"},"type":"CONCEALED","label":"PIN","value":"SENTINEL-1234"}]}'
        $bw = '{"id":"b","type":2,"name":"T","notes":"Security: PIN: SENTINEL-1234"}'
        @(script:Get-PairFinding $op $bw | Where-Object Finding -in 'FieldMissing', 'FieldValueDiffers', 'SectionsFlattened').Count | Should -Be 0
    }

    It 'does not let a similarly named section hide a changed value' {
        $op = '{"id":"o","title":"T","vault":{"name":"V"},"category":"SECURE_NOTE","sections":[{"id":"h","label":"Home"}],"fields":[{"id":"f","section":{"id":"h"},"type":"CONCEALED","label":"PIN","value":"SENTINEL-home"}]}'
        $bw = '{"id":"b","type":2,"name":"T","fields":[{"name":"Home: PIN","value":"SENTINEL-changed","type":1},{"name":"Homework: PIN","value":"SENTINEL-home","type":1}]}'
        @(script:Get-PairFinding $op $bw | Where-Object Finding -eq 'FieldValueDiffers').Count | Should -Be 1
    }

    It 'pairs same-title cards by their field values, whatever the Bitwarden order' {
        $pairs = InModuleScope DotfilesHelpers {
            $op = @(
                '{"id":"c1","title":"Card","vault":{"name":"V"},"category":"CREDIT_CARD","fields":[{"id":"ccnum","type":"CREDIT_CARD_NUMBER","label":"number","value":"SENTINEL 1111"}]}'
                '{"id":"c2","title":"Card","vault":{"name":"V"},"category":"CREDIT_CARD","fields":[{"id":"ccnum","type":"CREDIT_CARD_NUMBER","label":"number","value":"SENTINEL 2222"}]}'
            ) | ForEach-Object { ConvertTo-OnePasswordComparisonDigest -Item (ConvertFrom-Json -InputObject $_) }
            $bw = @(
                '{"id":"b2","type":3,"name":"Card","card":{"number":"SENTINEL2222"}}'
                '{"id":"b1","type":3,"name":"Card","card":{"number":"SENTINEL1111"}}'
            ) | ForEach-Object { ConvertTo-BitwardenComparisonDigest -Item (ConvertFrom-Json -InputObject $_) }
            (Find-PasswordComparisonMatch -OpItem @($op) -Bitwarden @($bw)).Pairs
        }
        ($pairs | Where-Object { $_.OnePassword.Id -eq 'c1' }).Bitwarden.Id | Should -Be 'b1'
        ($pairs | Where-Object { $_.OnePassword.Id -eq 'c2' }).Bitwarden.Id | Should -Be 'b2'
    }
}

Describe 'Password comparison helpers' {
    It 'normalizes a TOTP <Value> to its secret' -ForEach @(
        @{ Value = 'otpauth://totp/Example:me?secret=JBSWY3DPEHPK3PXP&issuer=Example' }
        @{ Value = 'jbsw y3dp ehpk 3pxp' }
        @{ Value = 'JBSWY3DPEHPK3PXP====' }
        @{ Value = 'otpauth://totp/x?issuer=a&secret=jbswy3dpehpk3pxp' }
    ) {
        InModuleScope DotfilesHelpers -Parameters @{ Value = $Value } {
            ConvertTo-PasswordComparisonText -Value $Value -Mode Totp
        } | Should -Be 'JBSWY3DPEHPK3PXP'
    }

    It 'reduces <Url> to <Key> and host <HostName>' -ForEach @(
        @{ Url = 'https://www.Example.com/'; Key = 'example.com'; HostName = 'example.com' }
        @{ Url = 'example.com/login'; Key = 'example.com/login'; HostName = 'example.com' }
        @{ Url = 'androidapp://com.example.app'; Key = 'com.example.app'; HostName = 'com.example.app' }
    ) {
        $result = InModuleScope DotfilesHelpers -Parameters @{ Url = $Url } { Get-PasswordComparisonUrlKey -Url $Url }
        $result.Key | Should -Be $Key
        $result.Host | Should -Be $HostName
    }

    It 'hashes values with SHA-256 and leaves empty values empty' {
        InModuleScope DotfilesHelpers { Get-PasswordComparisonHash -Text '' } | Should -Be ''
        InModuleScope DotfilesHelpers { Get-PasswordComparisonHash -Text 'abc' } | Should -Be 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'
    }

    It 'throws install guidance when <Tool> is not on PATH' -ForEach @(
        @{ Tool = 'op'; Message = '*1Password CLI (op) was not found*' }
        @{ Tool = 'bw'; Message = '*Bitwarden CLI (bw) was not found*' }
    ) {
        Mock -ModuleName DotfilesHelpers Get-Command { }
        { InModuleScope DotfilesHelpers -Parameters @{ Tool = $Tool } { Get-PasswordComparisonCliPath -Tool $Tool } } | Should -Throw $Message
    }
}

Describe 'Invoke-PasswordComparisonNative' {
    BeforeAll {
        $script:Shell = (Get-Process -Id $PID).Path
    }

    It 'passes stdin and returns stdout, stderr and the exit code separately' {
        $result = InModuleScope DotfilesHelpers -Parameters @{ Shell = $script:Shell } {
            Invoke-PasswordComparisonNative -FilePath $Shell -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', '$in = [Console]::In.ReadToEnd(); [Console]::Out.Write("got:" + $in); [Console]::Error.Write("oops"); exit 3') -InputText 'hello' -TimeoutSeconds 60
        }
        $result.ExitCode | Should -Be 3
        $result.StdOut | Should -Be 'got:hello'
        $result.StdErr | Should -Be 'oops'
        $result.TimedOut | Should -BeFalse
    }

    It 'kills a process that runs past the timeout' {
        $result = InModuleScope DotfilesHelpers -Parameters @{ Shell = $script:Shell } {
            Invoke-PasswordComparisonNative -FilePath $Shell -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30') -TimeoutSeconds 2
        }
        $result.TimedOut | Should -BeTrue
    }
}
