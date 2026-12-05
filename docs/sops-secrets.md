# 🔑 SOPS secrets on Windows

`Invoke-SopsOp` (in the `DotfilesHelpers` PowerShell module) edits, generates
and validates SOPS-encrypted dotenv files using an Age key stored in
1Password. It wraps the method that is known to work with `sops.exe` on
Windows.

## Why not `SOPS_AGE_KEY_CMD`

`SOPS_AGE_KEY_CMD` does not work with `sops.exe` on Windows. What does work is
putting a 1Password secret reference in a temporary env file and running
everything under `op run`:

```text
SOPS_AGE_KEY="op://<vault>/<item>/<field>"
op run --env-file=<temp> -- <command>
```

1Password resolves the reference into the child process environment and sops
reads the Age key from there. The helper creates the temp env file, deletes it
in a `finally` block and restores `SOPS_BIN` and `SOPS_EDITOR` to their
previous values.

## Usage

```powershell
# Edit in VS Code, then validate that the variables exist and are real values
Invoke-SopsOp -File services/app/secret.sops.env -Variable DB_PASSWORD, API_TOKEN

# Add missing variables as random values (NAME=BYTES, 16 to 1024 bytes)
Invoke-SopsOp -Mode Generate -File services/app/secret.sops.env -Variable DB_PASSWORD=32

# Validate only (no file changes)
Invoke-SopsOp -Mode Validate -File services/app/secret.sops.env -Variable DB_PASSWORD
```

| Parameter    | Purpose                                                                             |
| ------------ | ----------------------------------------------------------------------------------- |
| `-File`      | Encrypted dotenv file, relative to `-RepoRoot`.                                     |
| `-Reference` | `op://<vault>/<item>/<field>` of the Age key. Defaults to `$env:SOPS_OP_REFERENCE`. |
| `-Mode`      | `Edit` (default), `Generate` or `Validate`.                                         |
| `-Variable`  | Variable names to validate, or `NAME=BYTES` specs in Generate mode.                 |
| `-RepoRoot`  | Repository with the `scripts/` helpers. Defaults to the current directory.          |
| `-Force`     | Skip the confirmation prompt (the disclosure is still printed).                     |

Set the reference once per session instead of passing it every time:

```powershell
$env:SOPS_OP_REFERENCE = '<your op:// reference>'
```

The reference is never hardcoded in this repo, and the helper never prints it,
the Age key or any decrypted value.

### Repository requirements

The target repository supplies the scripts the helper calls, run through Git
Bash:

- `scripts/validate-sops-secrets.sh <file> <VAR names>`
- `scripts/generate-sops-secrets.sh <file> NAME=BYTES ...` (Generate mode)

`sops` is resolved with `mise which sops` from the target repository root, so
run `mise install` in that repository first. Git for Windows must be installed: the helper uses
`Git\bin\bash.exe` explicitly because a plain `bash` on PATH can be the WSL
launcher, where mise and `SOPS_BIN` are invisible.

## What happens, and what you are asked

Before any 1Password access the helper prints a disclosure and asks for
confirmation:

- how many `op run` calls will happen (each can show an authorization prompt),
- that the CLI authorization is broad but only the configured Age key
    reference is read, and nothing in 1Password changes,
- that Edit mode opens a plaintext temp file,
- which file changes.

`op run` resolves every `op://` value in the inherited environment, not only
the Age key reference. The helper therefore refuses to run when another
environment variable holds an `op://` reference (it names the variable, never
the value); unset it for that session first. `SOPS_OP_REFERENCE` is allowed
when it is the reference in use.

A failed step is **never retried automatically**. The error contains only the
step name and exit code; fix the cause and run the command again.

## Keep the plaintext out of VS Code Local History

`sops edit` writes the decrypted file to `%TEMP%\<digits>\secret.sops.env`.
VS Code Local History keeps a copy of edited files under
`%APPDATA%\Code\User\History\<hash>\`, which would leave plaintext secrets on
disk after the editor closes.

`chezmoi apply` therefore merges these entries into the user-level
`workbench.localHistory.exclude` setting of VS Code and VS Code Insiders:

```json
"workbench.localHistory.exclude": {
    "**/secret*.sops.env": true,
    "**/AppData/Local/Temp/**/secret*.sops.env": true,
    "**/Temp/*/secret*.sops.env": true
}
```

The merge adds only missing entries and keeps every other setting and comment.
A timestamped `.bak` is written next to `settings.json` before a change. A
missing `settings.json` is created exclusively (it never overwrites a file that
appears in the meantime) when the VS Code user directory exists. A VS Code
install that was never started is skipped with exit code 0, so chezmoi records
that run and does not repeat it. A file that cannot be parsed is left
untouched and makes the script exit non-zero, so chezmoi retries it on the
next `chezmoi apply`.

`Invoke-SopsOp -Mode Edit` warns for every VS Code installation whose
`settings.json` does not enable the exclusion (a missing, commented-out or
`false` entry does not count, and another installation's settings are not
accepted as proof). After installing or first starting VS Code, or after
fixing a skipped run, rerun the script yourself; a plain `chezmoi apply` does
not rerun it unless the script changed:

```powershell
pwsh -NoProfile -File "$(chezmoi source-path)\.chezmoiscripts\windows\run_onchange_50-set-vscode-local-history-exclude.ps1"
```

The patterns live in
`home/.chezmoiscripts/windows/run_onchange_50-set-vscode-local-history-exclude.ps1`.

Existing history copies are not removed. Check
`%APPDATA%\Code\User\History` for old `secret*.sops.env` entries and delete
them yourself.

## Troubleshooting

| Symptom                                           | Fix                                                                                     |
| ------------------------------------------------- | --------------------------------------------------------------------------------------- |
| `Could not resolve sops with 'mise which sops'`   | Run `mise install` in the target repository.                                            |
| `Git Bash ... was not found`                      | Install Git for Windows.                                                                |
| `does not look like a SOPS-encrypted dotenv file` | The file has no `sops_version=` line; check the path.                                   |
| Step failed with exit code N                      | Read the message above it, fix the cause, run the command again.                        |
| Exclude entries missing in `settings.json`        | Rerun the script from the Local History section; a plain `chezmoi apply` is not enough. |
