function Get-SopsE2ETools {
    <#
    .SYNOPSIS
        Locate the tools the Invoke-SopsOp end-to-end tests need.
    .DESCRIPTION
        Returns an object with Sops, AgeKeygen, Bash and Git paths and a Reason
        string that is empty when everything was found (or lists what is missing
        and how to install it). Binaries installed by mise are preferred over
        whatever is on PATH so the pinned versions are used.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot
    )

    $isWin = ($PSVersionTable.PSEdition -ne 'Core') -or $IsWindows

    function Find-E2ETool {
        param([string]$Name, [string]$MiseTool)

        # CI exports the resolved paths (SOPS_E2E_SOPS, SOPS_E2E_AGE_KEYGEN) after mise installs the tools.
        $override = [Environment]::GetEnvironmentVariable('SOPS_E2E_' + ($Name -replace '-', '_').ToUpperInvariant())
        if ($override -and (Test-Path -LiteralPath $override)) { return $override }

        if (Get-Command mise -ErrorAction SilentlyContinue) {
            Push-Location $RepoRoot
            try {
                $out = & mise which $Name 2>$null
                if ($LASTEXITCODE -eq 0 -and $out) {
                    $path = ([string]@($out)[0]).Trim()
                    if ($path -and (Test-Path -LiteralPath $path)) { return $path }
                }
                $dir = & mise where $MiseTool 2>$null
                if ($LASTEXITCODE -eq 0 -and $dir -and (Test-Path -LiteralPath $dir)) {
                    $found = Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.BaseName -eq $Name } | Select-Object -First 1
                    if ($found) { return $found.FullName }
                }
            }
            catch {
                Write-Verbose "mise lookup for $Name failed: $($_.Exception.Message)"
            }
            finally {
                Pop-Location
            }
        }

        # Fall back to the mise data directory in case mise itself is not on PATH.
        $dataDirs = @($env:MISE_DATA_DIR, $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'mise' }), $(if ($HOME) { Join-Path $HOME '.local/share/mise' })) |
            Where-Object { $_ }
        foreach ($dataDir in $dataDirs) {
            $installDir = Join-Path $dataDir "installs/$MiseTool"
            if (Test-Path -LiteralPath $installDir) {
                $found = Get-ChildItem -LiteralPath $installDir -Recurse -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.BaseName -eq $Name -or $_.BaseName -like "$Name-*" } |
                    Sort-Object FullName -Descending | Select-Object -First 1
                if ($found) { return $found.FullName }
            }
        }

        $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
        return $null
    }

    $bash = $null
    if ($isWin) {
        $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs' })) |
            Where-Object { $_ }
        foreach ($root in $roots) {
            $candidate = Join-Path $root 'Git\bin\bash.exe'
            if (Test-Path -LiteralPath $candidate) { $bash = $candidate; break }
        }
    }
    else {
        $cmd = Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $bash = $cmd.Source }
    }

    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1

    $tools = [pscustomobject]@{
        Sops      = Find-E2ETool -Name 'sops' -MiseTool 'sops'
        AgeKeygen = Find-E2ETool -Name 'age-keygen' -MiseTool 'age'
        Bash      = $bash
        Git       = if ($git) { $git.Source } else { $null }
        Reason    = ''
    }

    $missing = @()
    if (-not $tools.Sops) { $missing += 'sops' }
    if (-not $tools.AgeKeygen) { $missing += 'age-keygen' }
    if (-not $tools.Bash) { $missing += $(if ($isWin) { 'Git for Windows bash' } else { 'bash' }) }
    if (-not $tools.Git) { $missing += 'git' }
    if ($missing.Count -gt 0) {
        $tools.Reason = "Missing: $($missing -join ', '). Install sops and age with 'mise install sops age' (pinned in .mise.toml). (mise on PATH: $([bool](Get-Command mise -ErrorAction SilentlyContinue)); searched: $((@($env:MISE_DATA_DIR, $env:LOCALAPPDATA, $HOME) | Where-Object { $_ }) -join ', '))"
    }

    return $tools
}
