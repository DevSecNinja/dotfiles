function Get-PackageCacheStateEntry {
    param([hashtable]$State, [string]$Key)
    if ($State.Caches.ContainsKey($Key)) { return $State.Caches[$Key] }
    return $null
}

function Get-PackageCacheFileEntry {
    param([object]$Files, [string]$Path)
    if (-not $Files) { return $null }
    if ($Files -is [System.Collections.IDictionary]) {
        if ($Files.Contains($Path)) { return $Files[$Path] }
        return $null
    }
    $property = $Files.PSObject.Properties[$Path]
    if ($property) { return $property.Value }
    return $null
}

function Get-PackageCacheManagerName {
    @('NuGet', 'uv', 'npm', 'pip')
}

function ConvertTo-PackageCacheFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try { [IO.Path]::GetFullPath($Path.Trim().Trim('"')).TrimEnd('\', '/') }
    catch { $Path.Trim().Trim('"').TrimEnd('\', '/') }
}

function Test-PackageCachePathEqual {
    param([string]$Left, [string]$Right)
    $leftPath = ConvertTo-PackageCacheFullPath $Left
    $rightPath = ConvertTo-PackageCacheFullPath $Right
    return $leftPath -and $rightPath -and
        [string]::Equals($leftPath, $rightPath, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-PackageCacheUtcDateTime {
    param([object]$Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    [datetime]::Parse(
        [string]$Value,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind
    ).ToUniversalTime()
}

function Get-PackageCacheStatePath {
    if (-not $env:LOCALAPPDATA) { return $null }
    Join-Path (Join-Path $env:LOCALAPPDATA 'dotfiles') 'package-cache-health.json'
}

function Read-PackageCacheState {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @{ Version = 1; LastQuickCheckUtc = $null; Caches = @{} }
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($raw.Version -ne 1 -or $null -eq $raw.Caches) { throw 'Unsupported state file format.' }
        $caches = @{}
        foreach ($property in $raw.Caches.PSObject.Properties) {
            $caches[$property.Name] = $property.Value
        }
        return @{ Version = 1; LastQuickCheckUtc = $raw.LastQuickCheckUtc; Caches = $caches }
    }
    catch {
        Write-Warning "Package-cache health state could not be read; this run will establish a new baseline. $($_.Exception.Message)"
        return @{ Version = 1; LastQuickCheckUtc = $null; Caches = @{}; StateReadFailed = $true }
    }
}

function Write-PackageCacheState {
    param([string]$Path, [hashtable]$State)
    if (-not $Path) { throw 'LOCALAPPDATA is not set; the package-cache health baseline cannot be stored.' }
    $directory = Split-Path -Path $Path -Parent
    [void][IO.Directory]::CreateDirectory($directory)
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $State | ConvertTo-Json -Depth 12 |
            Set-Content -LiteralPath $temporaryPath -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $temporaryPath -Destination $Path -Force -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-PackageCacheSnapshot {
    param(
        [string]$Path,
        [Diagnostics.Stopwatch]$Stopwatch,
        [int]$BudgetMilliseconds,
        [int]$EntryLimit
    )

    $files = @{}
    $errors = [Collections.Generic.List[string]]::new()
    try {
        $rootAttributes = [IO.File]::GetAttributes($Path)
    }
    catch [IO.DirectoryNotFoundException] {
        return [pscustomobject]@{ Exists = $false; Complete = $true; Files = $files; Errors = @(); EntryCount = 0 }
    }
    catch [IO.FileNotFoundException] {
        return [pscustomobject]@{ Exists = $false; Complete = $true; Files = $files; Errors = @(); EntryCount = 0 }
    }
    catch {
        return [pscustomobject]@{
            Exists = $false
            Complete = $false
            Files = $files
            Errors = @("Could not inspect cache root '$Path': $($_.Exception.Message)")
            EntryCount = 0
        }
    }
    if ($rootAttributes -band [IO.FileAttributes]::ReparsePoint) {
        return [pscustomobject]@{
            Exists = $true
            Complete = $false
            Files = $files
            Errors = @("Cache root is a reparse point: $Path")
            EntryCount = 0
        }
    }
    if (-not ($rootAttributes -band [IO.FileAttributes]::Directory)) {
        return [pscustomobject]@{
            Exists = $true
            Complete = $false
            Files = $files
            Errors = @("Cache root is not a directory: $Path")
            EntryCount = 0
        }
    }

    $entries = 0
    $complete = $true
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Path)
    while ($pending.Count -gt 0) {
        if ($Stopwatch.ElapsedMilliseconds -ge $BudgetMilliseconds -or $entries -ge $EntryLimit) {
            $complete = $false
            break
        }
        $directory = $pending.Pop()
        try {
            foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
                if ($Stopwatch.ElapsedMilliseconds -ge $BudgetMilliseconds -or $entries -ge $EntryLimit) {
                    $complete = $false
                    break
                }
                $entries++
                try {
                    $attributes = [IO.File]::GetAttributes($child)
                    if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                        $complete = $false
                        $errors.Add("Skipped reparse point: $child")
                        continue
                    }
                    if ($attributes -band [IO.FileAttributes]::Directory) {
                        $pending.Push($child)
                        continue
                    }
                    $info = [IO.FileInfo]::new($child)
                    $files[(ConvertTo-PackageCacheFullPath $child)] = [pscustomobject]@{
                        Length = $info.Length
                        LastWriteUtc = $info.LastWriteTimeUtc.ToString('o')
                    }
                }
                catch {
                    $complete = $false
                    $errors.Add("$child`: $($_.Exception.Message)")
                }
            }
        }
        catch {
            $complete = $false
            $errors.Add("$directory`: $($_.Exception.Message)")
        }
        if (-not $complete) { break }
    }

    [pscustomobject]@{
        Exists = $true
        Complete = $complete
        Files = $files
        Errors = @($errors | Select-Object -First 5)
        EntryCount = $entries
    }
}

function Get-PackageCacheSnapshotChange {
    param([object]$Before, [hashtable]$After, [switch]$IgnoreNewFiles)
    $changed = [Collections.Generic.List[string]]::new()
    $latestWriteUtc = $null
    foreach ($file in $After.GetEnumerator()) {
        $previous = Get-PackageCacheFileEntry -Files $Before -Path $file.Key
        if (-not $previous) {
            if ($IgnoreNewFiles) { continue }
        }
        elseif ($previous.Length -eq $file.Value.Length -and
            $previous.LastWriteUtc -eq $file.Value.LastWriteUtc) { continue }

        $changed.Add($file.Key)
        $writeUtc = ConvertTo-PackageCacheUtcDateTime $file.Value.LastWriteUtc
        if ($null -eq $latestWriteUtc -or $writeUtc -gt $latestWriteUtc) {
            $latestWriteUtc = $writeUtc
        }
    }
    [pscustomobject]@{
        Count = $changed.Count
        Paths = @($changed | Select-Object -First 5)
        LatestWriteUtc = if ($latestWriteUtc) { $latestWriteUtc.ToString('o') } else { $null }
    }
}

function Get-PackageCacheSnapshotAfterProbe {
    param(
        [string]$Key,
        [string]$Path,
        [hashtable]$State,
        [Diagnostics.Stopwatch]$Stopwatch,
        [int]$BudgetMilliseconds,
        [int]$EntryLimit
    )
    $snapshot = Get-PackageCacheSnapshot -Path $Path -Stopwatch $Stopwatch `
        -BudgetMilliseconds $BudgetMilliseconds -EntryLimit $EntryLimit
    $entry = Get-PackageCacheStateEntry -State $State -Key $Key
    $hasPartialSnapshot = $entry -and $null -ne $entry.PartialFiles
    $beforeFiles = if ($hasPartialSnapshot) { $entry.PartialFiles } elseif ($entry) { $entry.Files } else { $null }
    $hasCompleteBaseline = $entry -and $entry.CompleteBaseline -eq $true
    $comparable = $snapshot.Complete -and $hasCompleteBaseline -and -not $hasPartialSnapshot
    $changes = if ($comparable) {
        Get-PackageCacheSnapshotChange -Before $beforeFiles -After $snapshot.Files
    }
    else { [pscustomobject]@{ Count = $null; Paths = @(); LatestWriteUtc = $null } }
    [pscustomobject]@{
        Complete = $snapshot.Complete
        Comparable = [bool]$comparable
        ChangedCount = $changes.Count
        ChangedPaths = $changes.Paths
        ChangedAtUtc = $changes.LatestWriteUtc
        Files = $snapshot.Files
    }
}

function Get-PackageCacheProbeActivityUtc {
    param([object]$Entry, [object]$Snapshot)
    $probeActivityUtc = $Entry.ProbeLastActivityUtc
    if ($Snapshot.ChangedCount -le 0 -or -not $Snapshot.ChangedAtUtc) { return $probeActivityUtc }
    $writeUtc = ConvertTo-PackageCacheUtcDateTime $Snapshot.ChangedAtUtc
    $previousUtc = if ($Entry.ProbeLastActivityUtc) {
        ConvertTo-PackageCacheUtcDateTime $Entry.ProbeLastActivityUtc
    }
    else { $null }
    if ($null -eq $previousUtc -or $writeUtc -gt $previousUtc) {
        return $writeUtc.ToString('o')
    }
    $probeActivityUtc
}

function Get-PackageCacheObservation {
    param(
        [string]$Key,
        [string]$Path,
        [hashtable]$State,
        [Diagnostics.Stopwatch]$Stopwatch,
        [int]$BudgetMilliseconds,
        [int]$EntryLimit,
        [datetime]$NowUtc,
        [int]$InactiveDays
    )

    $snapshot = Get-PackageCacheSnapshot -Path $Path -Stopwatch $Stopwatch `
        -BudgetMilliseconds $BudgetMilliseconds -EntryLimit $EntryLimit
    $previousEntry = Get-PackageCacheStateEntry -State $State -Key $Key
    $hasCompleteBaseline = $previousEntry -and $previousEntry.CompleteBaseline -eq $true
    $previousFiles = if ($hasCompleteBaseline) { $previousEntry.Files }
    elseif ($previousEntry -and $null -ne $previousEntry.PartialFiles) {
        $previousEntry.PartialFiles
    }
    elseif ($previousEntry) { $previousEntry.Files }
    else { $null }
    $changes = if ($previousEntry -and $hasCompleteBaseline) {
        Get-PackageCacheSnapshotChange -Before $previousFiles -After $snapshot.Files
    }
    elseif ($previousEntry -and -not $snapshot.Complete) {
        Get-PackageCacheSnapshotChange -Before $previousFiles -After $snapshot.Files -IgnoreNewFiles
    }
    else { [pscustomobject]@{ Count = $null; Paths = @(); LatestWriteUtc = $null } }
    $recentWriteCount = 0
    $latestWrite = $null

    foreach ($file in $snapshot.Files.GetEnumerator()) {
        $writeTime = ConvertTo-PackageCacheUtcDateTime $file.Value.LastWriteUtc
        if ($null -eq $latestWrite -or $writeTime -gt $latestWrite) { $latestWrite = $writeTime }
        if ($writeTime -ge $NowUtc.AddDays(-$InactiveDays)) { $recentWriteCount++ }
    }

    $firstObservedUtc = if ($previousEntry -and $previousEntry.FirstObservedUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.FirstObservedUtc
    }
    else { $NowUtc }
    $lastActivityUtc = if ($previousEntry -and $previousEntry.LastActivityUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.LastActivityUtc
    }
    elseif (-not $previousEntry) { $latestWrite }
    else { $null }
    if ($changes.Count -gt 0 -and $changes.LatestWriteUtc) {
        $latestChangedWrite = ConvertTo-PackageCacheUtcDateTime $changes.LatestWriteUtc
    }
    else { $latestChangedWrite = $null }
    if ($latestChangedWrite -and
        ($null -eq $lastActivityUtc -or $latestChangedWrite -gt $lastActivityUtc)) {
        $lastActivityUtc = $latestChangedWrite
    }
    $noActivitySinceUtc = if ($lastActivityUtc) { $null }
    elseif ($previousEntry -and $previousEntry.NoActivitySinceUtc) {
        ConvertTo-PackageCacheUtcDateTime $previousEntry.NoActivitySinceUtc
    }
    else { $firstObservedUtc }
    $inactive = if (-not $snapshot.Complete) { $null }
    elseif ($lastActivityUtc) { $lastActivityUtc -lt $NowUtc.AddDays(-$InactiveDays) }
    else { $noActivitySinceUtc -lt $NowUtc.AddDays(-$InactiveDays) }
    $growth = if (-not $snapshot.Complete) { 'Incomplete' }
    elseif (-not $previousEntry) { 'FirstObservation' }
    elseif (-not $hasCompleteBaseline) { 'BaselineEstablished' }
    elseif ($changes.Count -gt 0) { 'ChangedSinceLastCheck' }
    else { 'NoChangeObserved' }

    $State.Caches[$Key] = [pscustomobject]@{
        Path = $Path
        CompleteBaseline = [bool]($snapshot.Complete -or $hasCompleteBaseline)
        Files = if ($snapshot.Complete) { $snapshot.Files } elseif ($previousEntry) { $previousEntry.Files } else { @{} }
        PartialFiles = if ($snapshot.Complete) { $null } else { $snapshot.Files }
        FirstObservedUtc = $firstObservedUtc.ToString('o')
        LastActivityUtc = if ($lastActivityUtc) { $lastActivityUtc.ToString('o') } else { $null }
        ProbeLastActivityUtc = if ($previousEntry) { $previousEntry.ProbeLastActivityUtc } else { $null }
        NoActivitySinceUtc = if ($noActivitySinceUtc) { $noActivitySinceUtc.ToString('o') } else { $null }
    }

    [pscustomobject]@{
        Key = $Key
        Exists = $snapshot.Exists
        Complete = $snapshot.Complete
        EntryCount = $snapshot.EntryCount
        Errors = $snapshot.Errors
        HasBaseline = [bool]$hasCompleteBaseline
        ChangedCount = if ($snapshot.Complete -and $hasCompleteBaseline) { $changes.Count } else { $null }
        ObservedChangedCount = $changes.Count
        ChangedPaths = @($changes.Paths)
        Growth = $growth
        RecentWriteCount = $recentWriteCount
        LastActivityUtc = if ($lastActivityUtc) { $lastActivityUtc.ToString('o') } else { $null }
        ProbeLastActivityUtc = if ($previousEntry) { $previousEntry.ProbeLastActivityUtc } else { $null }
        Inactive = $inactive
    }
}

function ConvertTo-PackageCacheCommandLineArgument {
    param([string]$Argument)
    if ($Argument -notmatch '[\s"]') { return $Argument }

    $builder = [Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq '\') { $slashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (2 * $slashes + 1)))
            [void]$builder.Append('"')
            $slashes = 0
            continue
        }
        if ($slashes -gt 0) {
            [void]$builder.Append(('\' * $slashes))
            $slashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($slashes -gt 0) { [void]$builder.Append(('\' * (2 * $slashes))) }
    [void]$builder.Append('"')
    $builder.ToString()
}

function Invoke-PackageCacheProcessTreeTermination {
    param([Diagnostics.Process]$Process)

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $taskkillPath = Join-Path $env:SystemRoot 'System32\taskkill.exe'
        if (-not [IO.File]::Exists($taskkillPath)) {
            throw "Could not find taskkill.exe to stop process tree $($Process.Id)."
        }
        try {
            $taskkillOutput = @(& $taskkillPath /PID $Process.Id /T /F 2>&1)
            $taskkillExitCode = $LASTEXITCODE
        }
        catch {
            throw "Could not stop process tree $($Process.Id): $($_.Exception.Message)"
        }
        if ($taskkillExitCode -ne 0) {
            throw "Could not stop process tree $($Process.Id) (taskkill exit $taskkillExitCode): $($taskkillOutput -join ' ')"
        }
    }
    elseif (-not $Process.HasExited) {
        $Process.Kill()
    }

    if (-not $Process.WaitForExit(5000)) {
        throw "Timed-out process tree $($Process.Id) did not exit after termination."
    }
}

function Invoke-PackageCacheProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$WorkingDirectory,
        [int]$TimeoutSeconds = 20
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $argumentLine = (($Arguments | ForEach-Object {
        ConvertTo-PackageCacheCommandLineArgument ([string]$_)
    }) -join ' ')
    if ([IO.Path]::GetExtension($FilePath) -in @('.cmd', '.bat')) {
        $startInfo.FileName = $env:ComSpec
        $startInfo.Arguments = "/d /s /c `"`"$FilePath`" $argumentLine`""
    }
    else {
        $startInfo.FileName = $FilePath
        $startInfo.Arguments = $argumentLine
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    if ($WorkingDirectory) { $startInfo.WorkingDirectory = $WorkingDirectory }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $false; Output = ''; Error = 'Process did not start.' }
        }
        $outputTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { Invoke-PackageCacheProcessTreeTermination -Process $process }
            catch {
                throw "Process timed out after $TimeoutSeconds seconds, and its process tree could not be stopped. $($_.Exception.Message)"
            }
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true; Output = ''; Error = "Timed out after $TimeoutSeconds seconds." }
        }
        $process.WaitForExit()
        [pscustomobject]@{
            ExitCode = $process.ExitCode
            TimedOut = $false
            Output = $outputTask.Result.Trim()
            Error = $errorTask.Result.Trim()
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-PackageCacheManagerExecutable {
    param([string]$Manager)
    $name = switch ($Manager) {
        'NuGet' { 'dotnet' }
        'uv' { 'uv' }
        'npm' { 'npm.cmd' }
        'pip' { 'python' }
    }
    Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
}

function Get-PackageCacheEffectivePath {
    param([string]$Manager, [string]$Executable, [string]$WorkingDirectory)
    $arguments = switch ($Manager) {
        'NuGet' { @('nuget', 'locals', 'global-packages', '--list') }
        'uv' { @('cache', 'dir') }
        'npm' { @('config', 'get', 'cache') }
        'pip' { @('-m', 'pip', 'cache', 'dir') }
    }
    $result = Invoke-PackageCacheProcess -FilePath $Executable -Arguments $arguments `
        -WorkingDirectory $WorkingDirectory -TimeoutSeconds 10
    if ($result.TimedOut -or $result.ExitCode -ne 0) {
        return [pscustomobject]@{
            Path = $null
            Status = if ($result.TimedOut) { 'TimedOut' } else { 'QueryFailed' }
            Detail = if ($result.Error) { $result.Error } else { $result.Output }
        }
    }
    $path = $result.Output.Trim()
    if ($Manager -eq 'NuGet') {
        if ($path -match '(?im)global-packages:\s*(.+)$') { $path = $Matches[1].Trim() }
        else { $path = $null }
    }
    elseif ($Manager -eq 'pip' -and $path -match '(?im)^Cache location:\s*(.+)$') {
        $path = $Matches[1].Trim()
    }
    if (-not $path) {
        return [pscustomobject]@{ Path = $null; Status = 'Unparsed'; Detail = $result.Output }
    }
    [pscustomobject]@{ Path = $path; Status = 'Queried'; Detail = $null }
}

function Get-PackageCacheProbeEvidence {
    param([string]$Manager, [string]$TargetPath)
    if ($Manager -eq 'NuGet') {
        $packageFile = Join-Path $TargetPath 'newtonsoft.json\13.0.3\newtonsoft.json.13.0.3.nupkg'
        return [pscustomobject]@{
            Exists = [IO.File]::Exists($packageFile)
            Detail = if ([IO.File]::Exists($packageFile)) { $null } else { "Expected package file was not found: $packageFile" }
        }
    }
    if (-not [IO.Directory]::Exists($TargetPath)) {
        return [pscustomobject]@{ Exists = $false; Detail = "Cache directory was not found: $TargetPath" }
    }
    try {
        $entries = [IO.Directory]::EnumerateFileSystemEntries($TargetPath).GetEnumerator()
        $hasEntries = $entries.MoveNext()
        [pscustomobject]@{
            Exists = $hasEntries
            Detail = if ($hasEntries) { $null } else { "Cache directory is empty: $TargetPath" }
        }
    }
    catch {
        [pscustomobject]@{ Exists = $false; Detail = "Could not inspect cache directory '$TargetPath': $($_.Exception.Message)" }
    }
}

function Invoke-PackageCacheFunctionalProbe {
    param(
        [string]$Manager,
        [string]$Executable,
        [string]$TargetPath,
        [string]$WorkingDirectory = (Get-Location).Path
    )

    $temporaryDirectory = Join-Path $WorkingDirectory "dotfiles-cache-check-$([guid]::NewGuid().ToString('N'))"
    try {
        try { [void][IO.Directory]::CreateDirectory($temporaryDirectory) }
        catch {
            return [pscustomobject]@{
                Status = 'Failed'
                Detail = "Could not create temporary probe workspace under '$WorkingDirectory': $($_.Exception.Message)"
            }
        }
        switch ($Manager) {
            'NuGet' {
                $project = Join-Path $temporaryDirectory 'CacheProbe.csproj'
                @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Newtonsoft.Json" Version="13.0.3" />
  </ItemGroup>
</Project>
'@ | Set-Content -LiteralPath $project -Encoding UTF8
                $arguments = @('restore', $project, '--packages', $TargetPath, '-p:NuGetAudit=false', '--disable-parallel')
            }
            'uv' {
                $arguments = @('pip', 'install', '--no-deps', '--only-binary=:all:', '--target', $temporaryDirectory, 'packaging==24.2')
            }
            'npm' {
                $arguments = @('view', 'is-number@7.0.0', 'version', '--ignore-scripts', '--no-audit', '--fund=false')
            }
            'pip' {
                $arguments = @('-m', 'pip', 'download', '--no-deps', '--only-binary=:all:', '--dest', $temporaryDirectory, 'packaging==24.2')
            }
        }
        $result = Invoke-PackageCacheProcess -FilePath $Executable -Arguments $arguments `
            -WorkingDirectory $WorkingDirectory -TimeoutSeconds 30
        $cacheEvidence = Get-PackageCacheProbeEvidence -Manager $Manager -TargetPath $TargetPath
        [pscustomobject]@{
            Status = if ($result.TimedOut) { 'TimedOut' }
            elseif ($result.ExitCode -ne 0) { 'Failed' }
            elseif (-not $cacheEvidence.Exists) { 'NoCacheEvidence' }
            else { 'Passed' }
            Detail = if ($result.Error) { $result.Error }
            elseif (-not $cacheEvidence.Exists) { $cacheEvidence.Detail }
            else { $result.Output }
        }
    }
    finally {
        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-DevDrivePackageCache {
    <#
    .SYNOPSIS
        Checks Windows package-cache configuration, activity and functionality.
    .DESCRIPTION
        The default full check queries installed managers and performs bounded,
        no-install package probes.         Use -Quick for a filesystem-only check.
        -ApplyCheck enables the daily throttle used by chezmoi's apply script.
    .PARAMETER InactiveDays
        Number of days without observed cache writes before marking it inactive.
    .PARAMETER IntervalHours
        Minimum interval between apply-time checks. Zero disables that check.
    #>
    [CmdletBinding()]
    param(
        [switch]$Quick,
        [switch]$ApplyCheck,
        [ValidateRange(0, 8760)]
        [int]$IntervalHours = 24,
        [ValidateRange(1, 3650)]
        [int]$InactiveDays = 30,
        [ValidateRange(1, 60000)]
        [int]$BudgetMilliseconds = 2000,
        [ValidateRange(1, 20000)]
        [int]$EntryLimit = 2000
    )

    if (-not $Quick) {
        if (-not $PSBoundParameters.ContainsKey('BudgetMilliseconds')) { $BudgetMilliseconds = 10000 }
        if (-not $PSBoundParameters.ContainsKey('EntryLimit')) { $EntryLimit = 20000 }
    }

    $now = [datetime]::UtcNow
    $statePath = Get-PackageCacheStatePath
    $state = Read-PackageCacheState -Path $statePath
    if ($ApplyCheck) {
        if ($IntervalHours -eq 0) {
            return @(Get-PackageCacheManagerName | ForEach-Object {
                [pscustomobject]@{ Manager = $_; RunStatus = 'Disabled' }
            })
        }
        if ($state.LastQuickCheckUtc) {
            try {
                $lastRun = ConvertTo-PackageCacheUtcDateTime $state.LastQuickCheckUtc
                if ($now -lt $lastRun.AddHours($IntervalHours)) {
                    return @(Get-PackageCacheManagerName | ForEach-Object {
                        [pscustomobject]@{ Manager = $_; RunStatus = 'Throttled'; LastRunUtc = $lastRun }
                    })
                }
            }
            catch {
                Write-Warning "Package-cache health throttle timestamp is invalid; running a fresh check. $($_.Exception.Message)"
            }
        }
    }

    $drives = @(Get-DevDrivePath)
    if ($drives.Count -eq 0) {
        if ($ApplyCheck) {
            $state.LastQuickCheckUtc = $now.ToString('o')
            Write-PackageCacheState -Path $statePath -State $state
        }
        return @(Get-PackageCacheManagerName | ForEach-Object {
            [pscustomobject]@{ Manager = $_; RunStatus = 'NoDevDrive' }
        })
    }

    $root = Join-Path (Join-Path $drives[0] 'packages') ([Environment]::UserName)
    $caches = @(Get-DevDrivePackageCacheDefinition -Root $root)
    $pathBudget = [int][Math]::Max(50, [Math]::Floor($BudgetMilliseconds / ($caches.Count * 2)))
    $observations = @{}
    foreach ($cache in $caches) {
        $driveKey = "$($cache.Manager):D"
        $oldKey = "$($cache.Manager):C"
        $driveTimer = [Diagnostics.Stopwatch]::StartNew()
        $observations[$driveKey] = Get-PackageCacheObservation -Key $driveKey -Path $cache.TargetPath `
            -State $state -Stopwatch $driveTimer -BudgetMilliseconds $pathBudget `
            -EntryLimit $EntryLimit -NowUtc $now -InactiveDays $InactiveDays
        $oldTimer = [Diagnostics.Stopwatch]::StartNew()
        $observations[$oldKey] = Get-PackageCacheObservation -Key $oldKey -Path $cache.DefaultPath `
            -State $state -Stopwatch $oldTimer -BudgetMilliseconds $pathBudget `
            -EntryLimit $EntryLimit -NowUtc $now -InactiveDays $InactiveDays
    }

    $workingDirectory = (Get-Location).Path
    $results = foreach ($cache in $caches) {
        $driveObservation = $observations["$($cache.Manager):D"]
        $oldObservation = $observations["$($cache.Manager):C"]
        $userValue = Get-PackageCacheEnvironmentValue -Name $cache.Variable
        $processValue = [Environment]::GetEnvironmentVariable($cache.Variable, 'Process')
        $userMatches = Test-PackageCachePathEqual -Left $userValue -Right $cache.TargetPath
        $processMatches = Test-PackageCachePathEqual -Left $processValue -Right $cache.TargetPath
        $effectivePath = $null
        $effectiveStatus = 'NotQueried'
        $probeStatus = 'NotRun'
        $probeDCacheWrites = $null
        $probeOldCacheWrites = $null
        $probeDriveLastActivityUtc = $driveObservation.ProbeLastActivityUtc
        $probeOldLastActivityUtc = $oldObservation.ProbeLastActivityUtc
        $messages = [Collections.Generic.List[string]]::new()

        if (-not $userMatches) { $messages.Add("User $($cache.Variable) is '$userValue', expected '$($cache.TargetPath)'.") }
        if (-not $processMatches) { $messages.Add("Process $($cache.Variable) is '$processValue', expected '$($cache.TargetPath)'.") }
        if ($oldObservation.Growth -eq 'ChangedSinceLastCheck') {
            $changedPaths = $oldObservation.ChangedPaths -join ', '
            $messages.Add("The old C: cache at '$($cache.DefaultPath)' changed since the previous complete scan. Files: $changedPaths")
        }
        elseif ($oldObservation.HasBaseline -and $oldObservation.ObservedChangedCount -gt 0) {
            $changedPaths = $oldObservation.ChangedPaths -join ', '
            $messages.Add("The bounded scan observed $($oldObservation.ObservedChangedCount) changed file(s) in the old C: cache at '$($cache.DefaultPath)': $changedPaths")
        }
        if ($oldObservation.RecentWriteCount -gt 0) {
            $messages.Add("$($oldObservation.RecentWriteCount) old-cache file(s) have write timestamps within $InactiveDays days.")
        }
        if ($driveObservation.Inactive -eq $true) {
            $messages.Add("No cache writes observed within $InactiveDays days; review for cleanup.")
        }
        if (-not $driveObservation.Complete -or -not $oldObservation.Complete) {
            $scanErrors = @($driveObservation.Errors + $oldObservation.Errors)
            if ($scanErrors.Count -gt 0) {
                $messages.Add("Cache scan incomplete: $($scanErrors -join '; ')")
            }
        }

        if (-not $Quick) {
            $manager = Get-PackageCacheManagerExecutable -Manager $cache.Manager
            if (-not $manager) {
                $effectiveStatus = 'Unavailable'
                $probeStatus = 'Unavailable'
                $messages.Add("$($cache.Manager) command is not installed or not on PATH.")
            }
            else {
                $effective = Get-PackageCacheEffectivePath -Manager $cache.Manager `
                    -Executable $manager.Source -WorkingDirectory $workingDirectory
                $effectiveStatus = $effective.Status
                $effectivePath = $effective.Path
                if ($effective.Status -ne 'Queried') {
                    $messages.Add("$($cache.Manager) effective cache query: $($effective.Status). $($effective.Detail)")
                }
                elseif (-not (Test-PackageCachePathEqual -Left $effective.Path -Right $cache.TargetPath)) {
                    $effectiveStatus = 'Mismatch'
                    $messages.Add("$($cache.Manager) reports effective cache '$($effective.Path)', expected '$($cache.TargetPath)'.")
                    $probeStatus = 'NotRunMismatch'
                }
                else {
                    $probe = Invoke-PackageCacheFunctionalProbe -Manager $cache.Manager `
                        -Executable $manager.Source -TargetPath $cache.TargetPath `
                        -WorkingDirectory $workingDirectory
                    $probeStatus = $probe.Status
                    $probePathBudget = [int][Math]::Max(50, [Math]::Floor($BudgetMilliseconds / 2))
                    $probeDriveTimer = [Diagnostics.Stopwatch]::StartNew()
                    $probeDriveChanges = Get-PackageCacheSnapshotAfterProbe `
                        -Key "$($cache.Manager):D" -Path $cache.TargetPath -State $state `
                        -Stopwatch $probeDriveTimer -BudgetMilliseconds $probePathBudget -EntryLimit $EntryLimit
                    $probeOldTimer = [Diagnostics.Stopwatch]::StartNew()
                    $probeOldChanges = Get-PackageCacheSnapshotAfterProbe `
                        -Key "$($cache.Manager):C" -Path $cache.DefaultPath -State $state `
                        -Stopwatch $probeOldTimer -BudgetMilliseconds $probePathBudget -EntryLimit $EntryLimit
                    if ($state.Caches.ContainsKey("$($cache.Manager):D")) {
                        $driveState = $state.Caches["$($cache.Manager):D"]
                        if ($probeDriveChanges.Complete) {
                            $driveState.Files = $probeDriveChanges.Files
                            $driveState.PartialFiles = $null
                            $driveState.CompleteBaseline = $true
                        }
                        else { $driveState.PartialFiles = $probeDriveChanges.Files }
                        $driveState.ProbeLastActivityUtc = Get-PackageCacheProbeActivityUtc `
                            -Entry $driveState -Snapshot $probeDriveChanges
                        $probeDriveLastActivityUtc = $driveState.ProbeLastActivityUtc
                    }
                    if ($state.Caches.ContainsKey("$($cache.Manager):C")) {
                        $oldState = $state.Caches["$($cache.Manager):C"]
                        if ($probeOldChanges.Complete) {
                            $oldState.Files = $probeOldChanges.Files
                            $oldState.PartialFiles = $null
                            $oldState.CompleteBaseline = $true
                        }
                        else { $oldState.PartialFiles = $probeOldChanges.Files }
                        $oldState.ProbeLastActivityUtc = Get-PackageCacheProbeActivityUtc `
                            -Entry $oldState -Snapshot $probeOldChanges
                        $probeOldLastActivityUtc = $oldState.ProbeLastActivityUtc
                    }
                    $probeDCacheWrites = $probeDriveChanges.ChangedCount
                    $probeOldCacheWrites = $probeOldChanges.ChangedCount
                    if ($null -eq $probeDCacheWrites) {
                        $messages.Add('Dev Drive cache changes during the probe are unknown because the before/after snapshots were incomplete.')
                    }
                    elseif ($probeDCacheWrites -gt 0) {
                        $messages.Add("Observed $probeDCacheWrites file(s) change in the Dev Drive cache during the probe window.")
                    }
                    if ($null -eq $probeOldCacheWrites) {
                        $messages.Add('Old C: cache changes during the probe are unknown because the before/after snapshots were incomplete.')
                    }
                    elseif ($probeOldCacheWrites -gt 0) {
                        $messages.Add("Observed $probeOldCacheWrites file(s) change in the old C: cache during the probe window.")
                    }
                    if (-not $probeDriveChanges.Complete -or -not $probeOldChanges.Complete) {
                        $messages.Add('The post-probe cache scan was incomplete; probe write locations may be unknown.')
                    }
                    if ($probe.Status -ne 'Passed') {
                        $messages.Add("$($cache.Manager) functional probe $($probe.Status). $($probe.Detail)")
                    }
                }
            }
        }

        $probeDriveActivityRecent = $probeDriveLastActivityUtc -and
            (ConvertTo-PackageCacheUtcDateTime $probeDriveLastActivityUtc) -ge $now.AddDays(-$InactiveDays)
        [pscustomobject]@{
            Manager = $cache.Manager
            TargetPath = $cache.TargetPath
            UserPath = $userValue
            UserConfigStatus = if ($userMatches) { 'Match' } else { 'Mismatch' }
            ProcessPath = $processValue
            ProcessConfigStatus = if ($processMatches) { 'Match' } else { 'Mismatch' }
            EffectivePath = $effectivePath
            EffectiveConfigStatus = $effectiveStatus
            ProbeStatus = $probeStatus
            ProbeDCacheWrites = $probeDCacheWrites
            ProbeOldCacheWrites = $probeOldCacheWrites
            DriveLastActivityUtc = $driveObservation.LastActivityUtc
            DriveProbeLastActivityUtc = $probeDriveLastActivityUtc
            DriveActivityStatus = if ($driveObservation.RecentWriteCount -gt 0 -and -not $driveObservation.Complete) {
                'RecentWritesObservedIncompleteScan'
            }
            elseif (-not $driveObservation.Complete) { 'UnknownIncompleteScan' }
            elseif ($driveObservation.Inactive -eq $true -and $probeDriveActivityRecent) { 'InactiveProbeWritesObserved' }
            elseif ($driveObservation.Inactive -eq $true) { 'Inactive' }
            elseif ($driveObservation.LastActivityUtc) { 'ActiveByWriteTimestamp' }
            elseif ($probeDriveActivityRecent) { 'ProbeWritesObserved' }
            else { 'NoWritesObserved' }
            OldCachePath = $cache.DefaultPath
            OldCacheStatus = $oldObservation.Growth
            OldCacheChangedFiles = $oldObservation.ChangedCount
            OldCacheObservedChangedFiles = $oldObservation.ObservedChangedCount
            OldCacheChangedPaths = $oldObservation.ChangedPaths
            OldCacheRecentWriteFiles = $oldObservation.RecentWriteCount
            OldCacheLastActivityUtc = $oldObservation.LastActivityUtc
            OldCacheProbeLastActivityUtc = $probeOldLastActivityUtc
            ScanErrors = @($driveObservation.Errors + $oldObservation.Errors)
            ScanStatus = if ($driveObservation.Complete -and $oldObservation.Complete) { 'Complete' } else { 'Incomplete' }
            Messages = @($messages)
        }
    }

    if ($ApplyCheck) {
        $state.LastQuickCheckUtc = $now.ToString('o')
    }
    Write-PackageCacheState -Path $statePath -State $state

    @($results)
}
