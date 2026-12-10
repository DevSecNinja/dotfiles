#!/usr/bin/env pwsh
# Re-check after updates that can recreate the App Installer shortcuts.
param(
    [switch]$SkipApply
)

function Get-WindowsAppAliasData {
    param(
        [Parameter(Mandatory = $true)]
        [string]$LiteralPath
    )

    if (-not ("Dotfiles.StorePythonAlias" -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Dotfiles {
    public static class StorePythonAlias {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string path, uint access,
            uint share, IntPtr security, uint creation, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        static extern bool DeviceIoControl(SafeFileHandle handle, uint code,
            IntPtr input, uint inputSize, byte[] output, uint outputSize,
            out uint returned, IntPtr overlapped);

        public static byte[] Read(string path) {
            // OPEN_REPARSE_POINT reads the alias itself, not its executable target.
            using (var handle = CreateFile(path, 0, 7, IntPtr.Zero, 3,
                0x00200000 | 0x02000000, IntPtr.Zero)) {
                if (handle.IsInvalid) {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 2 || error == 3) return null;
                    throw new Win32Exception(error);
                }
                byte[] buffer = new byte[16384];
                uint returned;
                if (!DeviceIoControl(handle, 0x000900A8, IntPtr.Zero, 0,
                    buffer, (uint)buffer.Length, out returned, IntPtr.Zero)) {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 4390) return new byte[0]; // Not a reparse point.
                    throw new Win32Exception(error);
                }
                Array.Resize(ref buffer, (int)returned);
                return buffer;
            }
        }
    }
}
'@ -ErrorAction Stop
    }

    # Preserve an empty byte array (an ordinary file), distinct from a missing file.
    return ,([Dotfiles.StorePythonAlias]::Read($LiteralPath))
}

function Test-AppInstallerPythonAlias {
    param(
        [AllowEmptyCollection()]
        [byte[]]$Data
    )

    if ($Data.Length -eq 0) {
        return $false
    }
    if ($Data.Length -lt 8) {
        throw "Truncated reparse-point header."
    }
    if ([BitConverter]::ToUInt32($Data, 0) -ne [uint32]2147483675) {
        return $false
    }

    $dataLength = [BitConverter]::ToUInt16($Data, 4)
    if ($dataLength -lt 6 -or $dataLength + 8 -ne $Data.Length -or ($dataLength % 2) -ne 0) {
        throw "Invalid AppExecLink data length."
    }
    # The observed v3 layout starts with a version and NUL-separated UTF-16 strings.
    # Unknown layouts are never grounds for deletion.
    if ([BitConverter]::ToUInt32($Data, 8) -ne 3) {
        throw "Unrecognized AppExecLink version."
    }
    $text = [Text.Encoding]::Unicode.GetString($Data, 12, $dataLength - 4)
    $fields = $text.Split([char]0)
    if ($fields.Count -lt 4 -or $fields[-1] -ne "" -or
        [string]::IsNullOrWhiteSpace($fields[0]) -or
        [string]::IsNullOrWhiteSpace($fields[1]) -or
        [string]::IsNullOrWhiteSpace($fields[2])) {
        throw "Incomplete AppExecLink identity."
    }

    return $fields[0] -eq "Microsoft.DesktopAppInstaller_8wekyb3d8bbwe" -and
        $fields[1].StartsWith("Microsoft.DesktopAppInstaller_8wekyb3d8bbwe!", [StringComparison]::OrdinalIgnoreCase)
}

function Remove-StorePythonAlias {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$LocalAppData = $env:LOCALAPPDATA,

        [bool]$OnWindows = ($env:OS -eq "Windows_NT")
    )

    if (-not $OnWindows) {
        return
    }
    if ([string]::IsNullOrWhiteSpace($LocalAppData) -or
        -not [IO.Path]::IsPathRooted($LocalAppData)) {
        Write-Warning "Store Python aliases unchanged: LOCALAPPDATA must be an absolute path." -WarningAction Continue
        return
    }

    foreach ($name in @("python.exe", "python3.exe")) {
        $path = "$LocalAppData\Microsoft\WindowsApps\$name"
        $status = "Missing"
        try {
            $path = Join-Path $LocalAppData "Microsoft\WindowsApps\$name" -ErrorAction Stop
            $data = Get-WindowsAppAliasData -LiteralPath $path
            if ($null -ne $data) {
                $status = "Preserved"
                if (Test-AppInstallerPythonAlias -Data $data) {
                    $status = "WhatIf"
                    if ($PSCmdlet.ShouldProcess($path, "Remove App Installer Python shortcut")) {
                        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
                        $status = "Removed"
                        Write-Information "[OK] Removed App Installer shortcut: $path" -InformationAction Continue
                    }
                }
            }
        }
        catch {
            $status = "Failed"
            Write-Warning "Store Python alias unchanged at '$path': $($_.Exception.Message). Use Settings > App execution aliases to disable the App Installer entry manually." -WarningAction Continue
        }
        [pscustomobject]@{ Path = $path; Status = $status }
    }
}

if (-not $SkipApply) {
    Remove-StorePythonAlias | Out-Null
}
