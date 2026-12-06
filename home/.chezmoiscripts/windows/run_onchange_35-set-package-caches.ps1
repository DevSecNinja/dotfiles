$ErrorActionPreference = 'Stop'

# Load only the cache helpers; setup must not invoke unrelated profile tooling.
# Prefer the chezmoi source tree because applied files may not exist yet.
if ($env:CHEZMOI_SOURCE_DIR) {
    $helpers = Join-Path $env:CHEZMOI_SOURCE_DIR 'dot_config/powershell/modules/DotfilesHelpers/Public'
}
else {
    $helpers = Join-Path $HOME '.config/powershell/modules/DotfilesHelpers/Public'
}
. (Join-Path $helpers 'DevDrive.ps1')
. (Join-Path $helpers 'PackageCache.ps1')
Set-DevDrivePackageCache
