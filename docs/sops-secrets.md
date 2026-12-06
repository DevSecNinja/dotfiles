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

# Remove keys (no editor, no plaintext file), validate the rest and check the diff
Invoke-SopsOp -Mode Unset -File services/app/secret.sops.env -Remove OLD_TOKEN -Variable DB_PASSWORD, API_TOKEN -ShowDiff

# Validate only (no file changes)
Invoke-SopsOp -Mode Validate -File services/app/secret.sops.env -Variable DB_PASSWORD
```

| Parameter    | Purpose                                                                             |
| ------------ | ----------------------------------------------------------------------------------- |
| `-File`      | Encrypted dotenv file, relative to `-RepoRoot`.                                     |
| `-Reference` | `op://<vault>/<item>/<field>` of the Age key. Defaults to `$env:SOPS_OP_REFERENCE`. |
| `-Mode`      | `Edit` (default), `Generate`, `Unset` or `Validate`.                                |
| `-Variable`  | Variable names to validate, or `NAME=BYTES` specs in Generate mode.                 |
| `-Remove`    | Unset mode: keys to remove. They must exist and may not be in `-Variable`.          |
| `-ShowDiff`  | Unset mode: print `git diff --stat` and check removed keys show only as `-` lines.  |
| `-RepoRoot`  | Repository with the `scripts/` helpers. Defaults to the current directory.          |
| `-Force`     | Skip the confirmation prompt (the disclosure is still printed).                     |

### Removing keys (Unset mode)

`-Mode Unset` runs `sops unset --input-type dotenv --output-type dotenv <file> '["KEY"]'`
once per key under `op run`. Nothing is decrypted to disk and no editor opens.
When `-Variable` is given, the repository validator then checks those
variables. With `-ShowDiff` the helper prints `git diff --stat` for the file and
checks, without printing any value, that each removed key is gone from the file
and appears only as a removed (`-`) line in the diff, never as an added one.
The check fails the command otherwise. A key that was never committed has no
removed line; that is reported as informational.

### Supplying the reference

The `op://` reference is never stored in this repository. Use one of:

1. `-Reference 'op://<vault>/<item>/<field>'` for a single call.
2. `$env:SOPS_OP_REFERENCE = '<reference>'` for the current session.
3. A saved default so you never retype it: set it once as a user environment
    variable, then open a new terminal.

    ```powershell
    [Environment]::SetEnvironmentVariable('SOPS_OP_REFERENCE', '<your op:// reference>', 'User')
    ```

    The reference is only a pointer to the Age key, not the key itself, but
    keep it out of shared profiles and repositories.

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

Unset mode only needs the validator when `-Variable` is given, and `git` for `-ShowDiff`.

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

`SOPS_AGE_KEY_CMD` is cleared for the duration of the call (it does not work
with `sops.exe` on Windows) and restored afterwards, like `SOPS_BIN` and
`SOPS_EDITOR`.

## Keep the plaintext out of VS Code Local History

`sops edit` writes the decrypted file to `%TEMP%\<digits>\secret.sops.env`.
VS Code Local History keeps a copy of edited files under
`%APPDATA%\Code\User\History\<hash>\`, which would leave plaintext secrets on
disk after the editor closes.

These dotfiles do **not** change your VS Code user settings. Configure the
exclusion yourself, in a place that applies to the VS Code window that opens
the temp file. `code --wait` receives only the temp-file path, so it may open
in another workspace or an empty window that never loads the repository's
`.vscode/settings.json`. Either:

- add it to the user settings of the VS Code profile you normally use (works
    for every window of that profile), or
- add it to the repository's `.vscode/settings.json` and make sure the edit
    opens in a window of that workspace (for example, keep that workspace open
    in the running VS Code instance).

```json
"workbench.localHistory.exclude": {
    "**/secret*.sops.env": true,
    "**/AppData/Local/Temp/**/secret*.sops.env": true,
    "**/Temp/*/secret*.sops.env": true
}
```

`Invoke-SopsOp -Mode Edit` prints a static reminder about this in its
disclosure. It never reads or modifies any `settings.json`, so it cannot tell
whether the exclusion is in place.

Existing history copies are not removed. Check
`%APPDATA%\Code\User\History` for old `secret*.sops.env` entries and delete
them yourself.

## Troubleshooting

| Symptom                                           | Fix                                                              |
| ------------------------------------------------- | ---------------------------------------------------------------- |
| `Could not resolve sops with 'mise which sops'`   | Run `mise install` in the target repository.                     |
| `Git Bash ... was not found`                      | Install Git for Windows.                                         |
| `does not look like a SOPS-encrypted dotenv file` | The file has no `sops_version=` line; check the path.            |
| Step failed with exit code N                      | Read the message above it, fix the cause, run the command again. |
