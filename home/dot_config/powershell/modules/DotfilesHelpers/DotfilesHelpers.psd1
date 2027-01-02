@{
    # Module metadata
    RootModule        = 'DotfilesHelpers.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = 'a3e4b8c1-2d5f-4e6a-9b7c-8d0e1f2a3b4c'
    Author            = 'Jean-Paul van Ravensberg'
    Description       = 'Dotfiles helper functions for PowerShell profile management, system utilities, chezmoi, and winget.'

    # Minimum PowerShell version
    PowerShellVersion = '5.1'

    # Functions to export - explicitly listed to enable module auto-loading / lazy discovery
    FunctionsToExport = @(
        # Navigation
        'Set-LocationUp'
        'Set-LocationUpUp'
        'Set-LocationWorktree'
        'Get-ProjectWorktree'

        # Dev Drive / projects folder
        'Test-DevDriveSupported'
        'Get-DevDrivePath'
        'Get-ProjectsPath'
        'Set-DevDrivePackageCache'

        # System utilities
        'which'
        'touch'
        'mkcd'

        # Chezmoi utilities
        'Reset-ChezmoiScripts'
        'Reset-ChezmoiEntries'
        'Invoke-ChezmoiSigning'
        'Update-Chezmoi'

        # Copilot CLI
        'Connect-CopilotSsh'

        # Git credential switching
        'Invoke-GitWithCredentialSwitch'

        # Winget utilities
        'Test-WingetUpdates'
        'Invoke-WingetUpgrade'

        # Profile management
        'Edit-Profile'
        'Import-Profile'
        'Show-Aliases'

        # Module installation
        'Install-PowerShellModule'
        'Uninstall-PowerShellModule'
        'Install-GitPowerShellModule'
        'Add-ToPSModulePath'

        # Font management
        'Test-NerdFontInstalled'
        'Install-DotfilesNerdFont'
        'Set-WindowsTerminalFont'

        # Windows Terminal settings
        'Set-WindowsTerminalDefaultProfile'
        'Set-WindowsTerminalCopilotProfile'
        'Set-WindowsTerminalProfileCommandLine'

        # fastfetch status cache
        'Get-FastfetchStatusCacheDir'
        'Format-FastfetchStatusDuration'
        'Expand-FastfetchStatusToken'
        'Update-FastfetchStatusCache'
        'Test-FastfetchStatusStale'
        'Start-FastfetchStatusRefresh'
        'Write-FastfetchStatusFile'

        # Office 365 mail aliases
        'New-MailAlias'
        'Select-MailAlias'
        'Get-UsedMailAlias'
        'Get-UnusedMailAlias'
        'Set-MailAliasToArchived'
        'Get-GitHubRepoBaseline'
        'Get-GitHubRepoConfig'
        'Set-GitHubRepoConfig'
        'Get-GitHubAppCredential'
        'Get-CloudflareCredential'

        # Password manager migration comparison (1Password -> Bitwarden)
        'Compare-PasswordMigration'

        # SOPS secrets via 1Password
        'Invoke-SopsOp'
    )

    # No cmdlets, variables, or aliases exported from this module
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    # Private data
    PrivateData       = @{
        PSData = @{
            Tags       = @('dotfiles', 'profile', 'chezmoi', 'winget', 'office365')
            ProjectUri = 'https://github.com/DevSecNinja/dotfiles'
        }
    }
}
