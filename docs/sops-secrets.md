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
| `-Variable`  | Names to validate (Edit: missing ones open as empty lines), or `NAME=BYTES`.        |
| `-Remove`    | Unset mode: keys to remove. They must exist and may not be in `-Variable`.          |
| `-ShowDiff`  | Unset mode: print `git diff --stat` and check removed keys show only as `-` lines.  |
| `-RepoRoot`  | Repository with the `scripts/` helpers. Defaults to the current directory.          |
| `-Force`     | Skip the confirmation prompt (the disclosure is still printed).                     |

### Adding new keys (Edit mode)

In Edit mode, every `-Variable` name that the file does not contain yet opens
as an empty `NAME=` line at the end of the editor buffer, so you only type the
values:

```powershell
# NEW_TOKEN is not in the file yet: VS Code opens with an empty NEW_TOKEN= line
Invoke-SopsOp -File services/app/secret.sops.env -Variable NEW_TOKEN, DB_PASSWORD
```

How it stays safe:

- The placeholders exist only in the plaintext temp file that `sops edit`
    already creates. A small editor hook
    (`DotfilesHelpers/Scripts/Invoke-SopsPlaceholderEditor.ps1`, set as
    `SOPS_EDITOR` for that one call) adds the lines, runs `code --wait`, and
    afterwards removes every placeholder that is still exactly `NAME=`, also
    when sops reopens the editor after a parse error. No other
    plaintext file is written and no extra `op run` call (or 1Password prompt)
    is needed.
- sops re-encrypts with the file's own recipients and MAC, so existing keys,
    their order and comments are kept; new keys are appended at the end.
- Nothing empty is ever saved. Leave a line empty (or close the editor without
    changes) and that key stays absent. When no value was filled in at all, the
    file is untouched and sops reports `File has not changed, exiting.` (exit
    code 200, shown as a failed edit step). A key left empty then fails the
    validator as `missing variable: NAME`, which tells you what is still to do.
    No `CHANGE_ME`-style sentinel is written.
- If the editor fails or you press Ctrl+C, sops discards the temp file and the
    encrypted file is unchanged.

Existing keys are matched case-sensitively, like sops does. Keys that are
already in the file are edited as before.

`sops set` was considered and not used: it needs a value, so it would save an
empty encrypted placeholder before the editor opens, and removing an unfilled
one afterwards would need another decrypt and another `op run` call that can
itself fail and leave the placeholder behind.

### New files

`Invoke-SopsOp` only works on existing encrypted files and fails with
`File not found: ...` otherwise. Create a new file once from the repository
root with `sops edit <file>`: sops picks the recipients from the repository's
`.sops.yaml` creation rules and opens its example content, which you replace
with your keys. This needs only the public recipients, not the Age key. Set
`$env:SOPS_EDITOR = 'code --wait'` first to use VS Code (and keep the
[Local History](#keep-the-plaintext-out-of-vs-code-local-history) exclusion in
mind). After that, use `Invoke-SopsOp` as usual.

### Removing keys (Unset mode)

`-Mode Unset` runs `sops unset --input-type dotenv --output-type dotenv <file> '["KEY"]'`
once per key under `op run`. Nothing is decrypted to disk and no editor opens.
When `-Variable` is given, the repository validator then checks those
variables. With `-ShowDiff` the helper prints `git diff --stat` for the file and
checks, without printing any value, that each removed key is gone from the file
and appears only as a removed (`-`) line in the diff, never as an added one.
The check fails the command otherwise. A key that was never committed has no
removed line; that is reported as informational.

Key names are matched case-sensitively (`OLD_KEY` and `old_key` are distinct),
and a name repeated in `-Remove` is removed once. The diff check uses
`--no-ext-diff --no-textconv`, so it reads the raw encrypted diff and does not
need the Age key.

If a later step (the validator or the `-ShowDiff` check) fails, the removals
have already been written to the file, so rerunning the same command fails
with "not present". Instead:

1. Inspect what was removed: `git diff --stat -- <file>`.
2. Fix the cause, then retry only the keys that are still present.
3. If every requested key is already gone, run `-Mode Validate` (with the
    same `-Variable` list) to re-check the file.

### Supplying the reference

The `op://` reference is never stored in this repository (it is not a secret,
but the repository is public). Precedence: `-Reference` first, then
`$env:SOPS_OP_REFERENCE`. The saved default is stored **without** the `op://`
scheme (`<vault>/<item>/<field>`); the helper adds the scheme back (a full
`op://...` value is accepted too). Keeping the scheme out of the environment
matters because `op run` resolves every `op://` value it inherits, so a raw
reference in a user-level variable would be read by unrelated `op run` calls.
Use one of:

1. `-Reference 'op://<vault>/<item>/<field>'` for a single call. It wins over a
    saved default; the default is hidden from the `op` calls and restored
    afterwards.
2. `$env:SOPS_OP_REFERENCE = '<vault>/<item>/<field>'` for the current session.
3. A saved per-machine default so you never retype it (below).

#### Optional per-machine default (chezmoi)

`chezmoi init` asks once, on interactive runs only, for an optional
`sopsOpReference` (enter the full `op://<vault>/<item>/<field>` reference).
Leave it empty to skip: nothing is set and nothing breaks.
The value is stored only in the local chezmoi config
(`~/.config/chezmoi/chezmoi.yaml`), never in the repository. When set,
`chezmoi apply` exports it, without the `op://` prefix, as `SOPS_OP_REFERENCE`:

- Windows: a user-level environment variable, set by
    `home/.chezmoiscripts/windows/run_onchange_set-sops-op-reference.ps1.tmpl`.
    Open a new terminal afterwards.
- Linux/macOS/WSL: `export` in `~/.config/shell/chezmoi.sh` (bash/zsh) and
    `set -gx` in `~/.config/fish/conf.d/chezmoi.fish`.

Non-interactive runs (CI, Codespaces, no TTY) never prompt; they reuse an
existing value or leave it empty.

To configure it on a machine that does not have it yet, either:

```powershell
# Re-ask the prompt (previous answers are kept), then apply
chezmoi init --prompt
chezmoi apply
```

or set the user variable directly, without chezmoi:

```powershell
[Environment]::SetEnvironmentVariable('SOPS_OP_REFERENCE', '<vault>/<item>/<field>', 'User')
```

If neither `-Reference` nor `SOPS_OP_REFERENCE` is available, `Invoke-SopsOp`
stops before touching 1Password with a message that spells out both options.
When working with an agent on a machine that is not set up yet, the agent
should relay that message and ask you to configure it once; from then on the
default is used automatically in new terminals.

The helper never prints the reference, the Age key or any decrypted value.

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
- that Edit mode opens a plaintext temp file, and which missing keys it
    pre-fills as empty lines,
- which file changes.

`op run` resolves every `op://` value in the inherited environment, not only
the Age key reference. The helper therefore refuses to run when another
environment variable holds an `op://` reference (it names the variable, never
the value); unset it for that session first. `SOPS_OP_REFERENCE` is exempt: the
helper removes it from the environment while the `op` calls run and restores it
afterwards.

Every sops step (Edit, Generate, Unset and Validate) redacts the details of sops
parse errors, because sops quotes the offending line when it rejects malformed
dotenv input, for example plaintext pasted into an encrypted file (including an
`Input string ... does not match sops' data format` error). `op://` references
quoted in 1Password diagnostics are hidden too. A failure
never echoes them. In Edit mode sops then offers to re-open the editor ("Press
enter to return to the editor, or Ctrl+C to exit"): press Enter after fixing
the line, or Ctrl+C to stop. Every line must be `KEY=value`.

A failed step is **never retried automatically**. The error contains only the
step name and exit code; fix the cause and run the command again.

`SOPS_AGE_KEY_CMD` is cleared for the duration of the call (it does not work
with `sops.exe` on Windows) and restored afterwards, like `SOPS_BIN` and
`SOPS_EDITOR`.

## Keep the plaintext out of VS Code Local History

`sops edit` writes the decrypted file to `%TEMP%\<digits>\<file name>` (for
example `secret.sops.env`).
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
disclosure, naming the file you are editing. If the file name does not match
`secret*.sops.env`, adjust the patterns above to cover it. The helper never
reads or modifies any `settings.json`, so it cannot tell whether the exclusion
is in place (and cannot require it before editing).

Existing history copies are not removed. Check
`%APPDATA%\Code\User\History` for old `secret*.sops.env` entries and delete
them yourself.

## Testing

Unit tests (`tests/powershell/SopsSecrets.Tests.ps1`) mock the native calls.
End-to-end tests (`tests/powershell/SopsSecrets.E2E.Tests.ps1`, tag `E2E`) run
the real `sops` and `age` with a throwaway Age key and a throwaway git
repository. 1Password has no official mock, so a stub `op` fakes only
`op run --env-file F -- cmd` (resolving the fake reference to the throwaway
key) and fails on any other subcommand. They cover Edit (with an editor
stub, including pre-filled placeholders that are filled, left empty or all
left empty), Generate, Unset and Validate, including the real `sops set` and
`sops unset` index syntax, and check that no plaintext is left in `TEMP` and
that neither the key nor the reference is printed.

`sops` and `age` are pinned in `.mise.toml` (`mise install`). Without them the
E2E tests skip with a reason; set `SOPS_E2E_REQUIRED=1` to fail instead (CI
does). Run them locally with:

```powershell
.\tests\powershell\Invoke-PesterTests.ps1 -Tag E2E
```

## Troubleshooting

| Symptom                                           | Fix                                                                    |
| ------------------------------------------------- | ---------------------------------------------------------------------- |
| `No 1Password reference is configured ...`        | Run `chezmoi init --prompt` and `chezmoi apply`, or pass `-Reference`. |
| `Could not resolve sops with 'mise which sops'`   | Run `mise install` in the target repository.                           |
| `Git Bash ... was not found`                      | Install Git for Windows.                                               |
| `does not look like a SOPS-encrypted dotenv file` | The file has no `sops_version=` line; check the path.                  |
| `File not found: ...`                             | Create it once with `sops edit <file>`, see [New files](#new-files).   |
| `File has not changed, exiting.` (exit code 200)  | No value was entered; nothing was saved. Run again and fill the lines. |
| Step failed with exit code N                      | Read the message above it, fix the cause, run the command again.       |
