function Get-PackageCacheEnvironmentValue {
    param([string]$Name)
    [Environment]::GetEnvironmentVariable($Name, 'User')
}

function Set-PackageCacheEnvironmentValue {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Name, [string]$Value, [EnvironmentVariableTarget]$Target)
    if ($PSCmdlet.ShouldProcess("$Target environment variable $Name", 'Set cache path')) {
        [Environment]::SetEnvironmentVariable($Name, $Value, $Target)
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
    $caches = @(
        @{ Name = 'NUGET_PACKAGES'; Folder = 'nuget'; Source = Join-Path $env:USERPROFILE '.nuget\packages' }
        @{ Name = 'UV_CACHE_DIR'; Folder = 'uv'; Source = Join-Path $env:LOCALAPPDATA 'uv\cache' }
        @{ Name = 'npm_config_cache'; Folder = 'npm'; Source = Join-Path $env:LOCALAPPDATA 'npm-cache' }
        @{ Name = 'PIP_CACHE_DIR'; Folder = 'pip'; Source = Join-Path $env:LOCALAPPDATA 'pip\Cache' }
    )

    foreach ($cache in $caches) {
        $target = Join-Path $root $cache.Folder
        $sourcePath = [IO.Path]::GetFullPath($cache.Source).TrimEnd('\')
        $targetPath = [IO.Path]::GetFullPath($target).TrimEnd('\')
        if ($targetPath -eq $sourcePath -or
            $targetPath.StartsWith("$sourcePath\", [StringComparison]::OrdinalIgnoreCase) -or
            $sourcePath.StartsWith("$targetPath\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Cache source and destination must not overlap: $sourcePath and $targetPath"
        }
        if (-not $PSCmdlet.ShouldProcess($target, "Configure $($cache.Name) package cache")) { continue }
        New-Item -ItemType Directory -Path $target -Force -ErrorAction Stop | Out-Null
        $parent = Get-Item -LiteralPath $target -Force -ErrorAction Stop
        while ($parent) {
            if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing to configure cache through a reparse point: $($parent.FullName)"
            }
            $parent = $parent.Parent
        }
        $previous = Get-PackageCacheEnvironmentValue -Name $cache.Name
        if ($previous -ne $target) {
            Set-PackageCacheEnvironmentValue -Name $cache.Name -Value $target -Target User
        }
        Set-PackageCacheEnvironmentValue -Name $cache.Name -Value $target -Target Process
        Write-Information "[OK] $($cache.Name)=$target (user and current process)" -InformationAction Continue

        if (-not $Migrate -or -not (Test-Path -LiteralPath $cache.Source)) { continue }
        if ($previous -and $previous -ne $target -and $previous -ne $cache.Source) {
            Write-Warning "Custom cache '$previous' was not moved. Default cache: $($cache.Source)"
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($cache.Source, "Move cache contents to $target")) { continue }
        # Never traverse junctions, including junctions in the source's parents.
        $parent = Get-Item -LiteralPath $cache.Source -Force -ErrorAction Stop
        while ($parent) {
            if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing to migrate cache through a reparse point: $($parent.FullName)"
            }
            $parent = $parent.Parent
        }
        if ((Read-Host "Close builds and package managers. Type MOVE to move '$($cache.Source)' to '$target' and remove copied source files") -cne 'MOVE') {
            Write-Information "[SKIP] Retained $($cache.Source)" -InformationAction Continue
            continue
        }
        Get-Command robocopy.exe -ErrorAction Stop | Out-Null
        & robocopy.exe $cache.Source $target /E /MOVE /XJ /XJF /R:0 /W:0 /NFL /NDL /NP
        if ($LASTEXITCODE -ge 8) {
            throw "Cache migration failed (robocopy exit $LASTEXITCODE). Files may remain in both locations; close tools and retry."
        }
        Write-Information "[OK] Migrated $($cache.Source). Linked entries were excluded." -InformationAction Continue
    }
    Write-Information 'Restart terminals, IDEs and other package-manager hosts to use the persistent cache settings.' -InformationAction Continue
}
