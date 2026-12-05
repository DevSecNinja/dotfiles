#!/usr/bin/env pwsh
# Keep SOPS plaintext editor files out of VS Code Local History.
#
# `sops edit` writes the decrypted file to %TEMP%\<digits>\secret.sops.env. When
# it is opened in VS Code, Local History keeps a plaintext copy under
# %APPDATA%\Code\User\History, so these globs are added to the USER-level
# workbench.localHistory.exclude setting.
#
# VS Code owns settings.json, so only the missing patterns are merged in; every
# other setting and comment is left alone (see Set-VSCodeLocalHistoryExclude).
# The patterns are embedded literally below so chezmoi's run-onchange content
# hash changes, and this re-runs, whenever the list changes.
#
# Deliberately NOT a .tmpl (see run_onchange_set-windows-terminal-powershell-args.ps1):
# .chezmoiignore already drops .chezmoiscripts/windows/** on non-Windows, and
# CHEZMOI_SOURCE_DIR is exported to every script chezmoi runs.
$ErrorActionPreference = "Stop"

if ($env:CHEZMOI_SOURCE_DIR) {
    $modulePath = Join-Path $env:CHEZMOI_SOURCE_DIR "dot_config/powershell/modules/DotfilesHelpers"
}
else {
    $modulePath = Join-Path $HOME ".config/powershell/modules/DotfilesHelpers"
}

if (Test-Path $modulePath) {
    Import-Module $modulePath -Force -DisableNameChecking
}
else {
    Write-Error "DotfilesHelpers module not found at: $modulePath"
    exit 1
}

$patterns = @(
    '**/secret*.sops.env'
    '**/AppData/Local/Temp/**/secret*.sops.env'
    '**/Temp/*/secret*.sops.env'
)

Write-Host "Excluding SOPS plaintext files from VS Code Local History..." -ForegroundColor Cyan
$results = @(Set-VSCodeLocalHistoryExclude -Pattern $patterns -CreateIfMissing)

if ($results.Count -eq 0) {
    Write-Host "[SKIP] No VS Code user directory found to update" -ForegroundColor Yellow
}

# A non-zero exit keeps chezmoi from recording this run, so the next apply retries.
if ($results | Where-Object { $_.Status -eq 'Error' }) {
    Write-Error "Could not update every VS Code settings file; fix the reported problem and run chezmoi apply again."
    exit 1
}
