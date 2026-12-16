<#
.SYNOPSIS
    SOPS editor hook used by Invoke-SopsOp: add empty NAME= lines for missing
    keys, run the real editor, then drop the lines that are still empty.

.DESCRIPTION
    Invoke-SopsOp points SOPS_EDITOR at this script when -Variable names keys
    that the encrypted file does not have yet. sops decrypts into its own temp
    file and runs the editor on it; this script works only on that file, so no
    other plaintext file is written and every change is encrypted by sops with
    the file's existing recipients. A requested key the user leaves empty (exactly
    `NAME=`) is removed again before sops re-encrypts, so it never reaches the
    encrypted file, also when sops reopens the editor after a parse error. Pass
    only keys that the encrypted file does not have. If the editor fails, sops
    discards the temp file.

    Arguments are positional and read from $args, so editor options such as
    --wait are never bound as PowerShell parameters:
        <NAME,NAME,...> <editor> [editor arguments...] <file>
    sops appends <file>. Only fixed error text is printed, never file content.
#>

$ErrorActionPreference = 'Stop'

if ($args.Count -lt 3) {
    [Console]::Error.WriteLine('sops placeholder editor: expected <NAME,...> <editor> [args...] <file>.')
    exit 2
}

$names = @("$($args[0])".Split(',') | Where-Object { $_ })
foreach ($name in $names) {
    if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
        [Console]::Error.WriteLine('sops placeholder editor: invalid variable name.')
        exit 2
    }
}
$editor = "$($args[1])"
$editorArgs = @($args[2..($args.Count - 1)] | ForEach-Object { "$_" })
$path = $editorArgs[-1]
$utf8 = New-Object System.Text.UTF8Encoding($false)

$text = [System.IO.File]::ReadAllText($path)
$added = @($names | Where-Object { $text -cnotmatch "(?m)^$([regex]::Escape($_))=" })
$prefix = ''
if ($added.Count -gt 0) {
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    if ($text.Length -gt 0 -and -not $text.EndsWith("`n")) { $prefix = $newline }
    $block = (($added | ForEach-Object { "$_=" }) -join $newline) + $newline
    [System.IO.File]::WriteAllText($path, $text + $prefix + $block, $utf8)
}

$exitCode = 1
try {
    & $editor @editorArgs
    $exitCode = $LASTEXITCODE
}
catch {
    [Console]::Error.WriteLine("sops placeholder editor: could not run the editor '$editor'.")
}
finally {
    # Clean up every requested key, not only the ones added in this run: when sops
    # reopens the editor after a parse error, a key filled in the first run is no
    # longer "added" but may have been cleared again. Invoke-SopsOp passes only
    # keys the encrypted file does not have, so an empty line is always a placeholder.
    if ($names.Count -gt 0 -and (Test-Path -LiteralPath $path)) {
        $edited = [System.IO.File]::ReadAllText($path)
        $cleaned = $edited
        foreach ($name in $names) {
            $cleaned = $cleaned -creplace "(?m)^$([regex]::Escape($name))=\r?(\n|\z)", ''
        }
        # Nothing filled in: restore the exact original so sops sees no change.
        if ($cleaned -ceq ($text + $prefix)) { $cleaned = $text }
        if ($cleaned -cne $edited) {
            [System.IO.File]::WriteAllText($path, $cleaned, $utf8)
        }
    }
}

exit $exitCode
