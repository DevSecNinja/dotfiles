function Get-PackageCacheEnvironmentValue {
    param([string]$Name)
    [Environment]::GetEnvironmentVariable($Name, 'User')
}

function Get-DevDrivePackageCacheDefinition {
    param([string]$Root)

    $userProfile = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    @(
        [pscustomobject]@{
            Manager = 'NuGet'
            Variable = 'NUGET_PACKAGES'
            Folder = 'nuget'
            DefaultPath = Join-Path $userProfile '.nuget\packages'
        }
        [pscustomobject]@{
            Manager = 'uv'
            Variable = 'UV_CACHE_DIR'
            Folder = 'uv'
            DefaultPath = Join-Path $env:LOCALAPPDATA 'uv\cache'
        }
        [pscustomobject]@{
            Manager = 'npm'
            Variable = 'npm_config_cache'
            Folder = 'npm'
            DefaultPath = Join-Path $env:LOCALAPPDATA 'npm-cache'
        }
        [pscustomobject]@{
            Manager = 'pip'
            Variable = 'PIP_CACHE_DIR'
            Folder = 'pip'
            DefaultPath = Join-Path $env:LOCALAPPDATA 'pip\Cache'
        }
    ) | ForEach-Object {
        $_ | Add-Member -NotePropertyName TargetPath -NotePropertyValue (Join-Path $Root $_.Folder) -PassThru
    }
}

function Set-PackageCacheEnvironmentValue {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Name, [string]$Value, [EnvironmentVariableTarget]$Target)
    if ($PSCmdlet.ShouldProcess("$Target environment variable $Name", 'Set cache path')) {
        [Environment]::SetEnvironmentVariable($Name, $Value, $Target)
    }
}

function Assert-PackageCacheNoReparsePoint {
    param([string]$Path, [string]$Purpose)
    # Check the nearest existing item and every parent, so linked paths are
    # rejected before anything is created or moved through them.
    $existing = $Path
    while ($existing -and -not (Test-Path -LiteralPath $existing)) {
        $existing = Split-Path -Path $existing -Parent
    }
    if (-not $existing) { return }
    $item = Get-Item -LiteralPath $existing -Force -ErrorAction Stop
    while ($item) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Refusing to $Purpose through a reparse point: $($item.FullName)"
        }
        $item = $item.Parent
    }
}

function Set-DevDrivePackageCache {
    <#
    .SYNOPSIS
        Places Windows package caches on the first detected Dev Drive.
    .DESCRIPTION
        Sets user and process environment variables without deleting old caches.
        Uses the existing DEV_DRIVE override and fixed ReFS detection.
        Other running applications must be restarted to inherit the settings.
    .PARAMETER Migrate
        Offers to move each default cache with robocopy. Type MOVE for each
        cache after closing package managers and builds. Custom paths are left
        untouched. A failed move may leave files at both locations; rerun safely.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$Migrate)

    if (-not (Test-DevDriveSupported)) { return }
    $drives = @(Get-DevDrivePath)
    if ($drives.Count -eq 0) {
        Write-Information '[SKIP] No Dev Drive detected; package caches are unchanged.' -InformationAction Continue
        return
    }

    $root = Join-Path (Join-Path $drives[0] 'packages') ([Environment]::UserName)
    $caches = @(Get-DevDrivePackageCacheDefinition -Root $root)

    foreach ($cache in $caches) {
        $target = $cache.TargetPath
        $sourcePath = [IO.Path]::GetFullPath($cache.DefaultPath).TrimEnd('\')
        $targetPath = [IO.Path]::GetFullPath($target).TrimEnd('\')
        if ($targetPath -eq $sourcePath -or
            $targetPath.StartsWith("$sourcePath\", [StringComparison]::OrdinalIgnoreCase) -or
            $sourcePath.StartsWith("$targetPath\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Cache source and destination must not overlap: $sourcePath and $targetPath"
        }
        if (-not $PSCmdlet.ShouldProcess($target, "Configure $($cache.Variable) package cache")) { continue }
        Assert-PackageCacheNoReparsePoint -Path $target -Purpose 'configure cache'
        New-Item -ItemType Directory -Path $target -Force -ErrorAction Stop | Out-Null
        $previous = Get-PackageCacheEnvironmentValue -Name $cache.Variable
        $previousPath = $null
        if ($previous) {
            try { $previousPath = [IO.Path]::GetFullPath($previous).TrimEnd('\', '/') }
            catch { $previousPath = $previous }
        }
        if ($previousPath -ne $targetPath) {
            Set-PackageCacheEnvironmentValue -Name $cache.Variable -Value $target -Target User
        }
        Set-PackageCacheEnvironmentValue -Name $cache.Variable -Value $target -Target Process
        Write-Information "[OK] $($cache.Variable)=$target (user and current process)" -InformationAction Continue

        if (-not $Migrate -or -not (Test-Path -LiteralPath $cache.DefaultPath)) { continue }
        if ($previousPath -and $previousPath -ne $targetPath -and $previousPath -ne $sourcePath) {
            Write-Warning "Custom cache '$previous' was not moved. Default cache: $($cache.DefaultPath)"
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($cache.DefaultPath, "Move cache contents to $target")) { continue }
        Assert-PackageCacheNoReparsePoint -Path $cache.DefaultPath -Purpose 'migrate cache'
        if ((Read-Host "Close builds and package managers. Type MOVE to move '$($cache.DefaultPath)' to '$target' and remove copied source files") -cne 'MOVE') {
            Write-Information "[SKIP] Retained $($cache.DefaultPath)" -InformationAction Continue
            continue
        }
        Get-Command robocopy.exe -ErrorAction Stop | Out-Null
        # Robocopy exit codes 1-7 indicate success; interpret them explicitly.
        $PSNativeCommandUseErrorActionPreference = $false
        & robocopy.exe $cache.DefaultPath $target /E /MOVE /XJ /XJF /R:0 /W:0 /NFL /NDL /NP
        if ($LASTEXITCODE -ge 8) {
            throw "Cache migration failed (robocopy exit $LASTEXITCODE). Files may remain in both locations; close tools and retry."
        }
        Write-Information "[OK] Migrated $($cache.DefaultPath). Linked entries were excluded." -InformationAction Continue
    }
    Write-Information 'Restart terminals, IDEs and other package-manager hosts to use the persistent cache settings.' -InformationAction Continue
}
