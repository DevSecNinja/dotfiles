$ErrorActionPreference = 'Stop'

try {
    if ($env:CHEZMOI_SOURCE_DIR) {
        $helpers = Join-Path $env:CHEZMOI_SOURCE_DIR 'dot_config\powershell\modules\DotfilesHelpers\Public'
    }
    else {
        $helpers = Join-Path $HOME '.config\powershell\modules\DotfilesHelpers\Public'
    }
    . (Join-Path $helpers 'DevDrive.ps1')
    . (Join-Path $helpers 'PackageCache.ps1')
    . (Join-Path $helpers 'PackageCacheHealth.ps1')

    $intervalHours = 24
    if (-not [string]::IsNullOrWhiteSpace($env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS)) {
        $parsedInterval = 0
        if (-not [int]::TryParse($env:DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS, [ref]$parsedInterval) -or
            $parsedInterval -lt 0 -or $parsedInterval -gt 8760) {
            throw 'DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS must be an integer from 0 to 8760.'
        }
        $intervalHours = $parsedInterval
    }

    $results = @(Test-DevDrivePackageCache -Quick -ApplyCheck -IntervalHours $intervalHours)
    foreach ($result in $results) {
        if ($result.RunStatus -eq 'Busy') {
            if ($result.Manager -eq 'NuGet') {
                Write-Warning 'Package-cache check skipped because another package-cache health check is already running.'
            }
            continue
        }
        if ($result.RunStatus -in @('Disabled', 'Throttled', 'NoDevDrive')) {
            if ($result.Manager -eq 'NuGet') {
                Write-Information "Package-cache check: $($result.RunStatus)." -InformationAction Continue
            }
            continue
        }
        if ($result.Messages.Count -gt 0 -or $result.ScanStatus -eq 'Incomplete') {
            $detail = if ($result.Messages.Count -gt 0) { $result.Messages -join ' ' } else { 'The bounded scan was incomplete.' }
            Write-Warning "$($result.Manager) package-cache check: $detail"
        }
    }
}
catch {
    Write-Warning "Package-cache health check failed; chezmoi apply will continue. $($_.Exception.Message)"
}
