# 🔍 Password Migration Comparison

`Compare-PasswordMigration` (in the `DotfilesHelpers` PowerShell module) proves
what arrived after a 1Password → Bitwarden import, for example 1Password for iOS
Credential Exchange into a self-hosted Bitwarden. It reads both sides in memory
with the `op` and `bw` CLIs, pairs the items and lists, per item, what is
missing or different.

It is read-only and independent of the pre-migration checker
(`Test-PasswordMigration`): that one predicts problems before the import, this
one checks the result afterwards.

## Usage

```powershell
# 1. Bitwarden CLI: point it at your server and unlock (once per session)
bw config server "https://vault.$env:DOMAINNAME"
bw login
$env:BW_SESSION = bw unlock --raw

# 2. Compare; 1Password asks once to approve op
$f = Compare-PasswordMigration -ServerUrl "https://vault.$env:DOMAINNAME"

# 3. Look at the results
$f | Where-Object Severity -eq 'Error' | Format-Table Finding, Title, Vault, State, Detail -AutoSize
$f | Where-Object Finding -eq 'MissingItem'
$f | Export-Csv "$HOME\Desktop\bitwarden-import-check.csv" -NoTypeInformation   # optional; holds no secrets

# 4. Lock Bitwarden again
bw lock; Remove-Item Env:BW_SESSION
```

| Parameter        | Purpose                                                             |
| ---------------- | ------------------------------------------------------------------- |
| `ServerUrl`      | Optional. Fail unless `bw` is configured for this server.           |
| `BatchSize`      | Items per `op item get -` call (default 250).                       |
| `TimeoutSeconds` | Per `op`/`bw` call, including the 1Password approval (default 600). |
| `NoSummary`      | Skip the printed summary; only return the findings.                 |

## Output

One object per finding with `Severity`, `Finding`, `Title`, `Vault`, `State`
(`ACTIVE`/`ARCHIVED`), `Category`, `BitwardenType`, `BitwardenFolder`, `Detail`,
`MatchedBy`, `OnePasswordId` and `BitwardenId`, sorted errors first. A summary
prints the Bitwarden server, item counts on both sides, how items were matched
and the number of rows per finding type.

| Finding                  | Severity     | Meaning                                                                                    |
| ------------------------ | ------------ | ------------------------------------------------------------------------------------------ |
| `MissingItem`            | Error        | No Bitwarden item with this title.                                                         |
| `PasswordDiffers`        | Error        | Login password differs or is missing.                                                      |
| `UsernameDiffers`        | Error        | Login username differs or is missing.                                                      |
| `TotpMissing`            | Error        | The one-time password secret did not arrive.                                               |
| `TotpDiffers`            | Error        | The one-time password secret differs.                                                      |
| `PasskeyMissing`         | Error        | 1Password shows a passkey, Bitwarden has none (see limits).                                |
| `AmbiguousMatch`         | Warning      | Several items share the matching key; the pair was chosen by value overlap. Check by hand. |
| `UrlsMissing`            | Warning      | Websites not on the Bitwarden item (hosts listed).                                         |
| `FieldMissing`           | Warning      | Fields whose value is nowhere on the Bitwarden item (labels listed as `Section > label`).  |
| `FieldValueDiffers`      | Warning      | A Bitwarden field with the same label holds another value.                                 |
| `NotesDiffer`            | Warning/Info | Notes differ; Info when Bitwarden only added lines.                                        |
| `AttachmentsMissing`     | Warning      | Files or documents not transferred (count).                                                |
| `TypeMapped`             | Warning/Info | Category became another Bitwarden type; Info when Bitwarden has no equivalent type.        |
| `ArchiveStateDiffers`    | Warning      | Archived on one side only.                                                                 |
| `SectionsFlattened`      | Info         | Fields arrived as custom fields, but the section name is gone.                             |
| `TagsLost`               | Info         | Bitwarden has no tags.                                                                     |
| `FolderMapping`          | Info         | One row per 1Password vault → Bitwarden folder pair, with the item count.                  |
| `UnmatchedBitwardenItem` | Info         | A Bitwarden item with no 1Password counterpart.                                            |

## How it works

1. Checks `$env:BW_SESSION`, then `bw status` (must be `unlocked`), `bw sync`,
    `bw list items`, `bw list items --archived` and `bw list folders`.
2. `op item list --include-archive`, then that list in batches into
    `op item get - --include-archive`.
3. Pairs items on title + primary username + first website host, then the rest
    on title alone. With duplicates, each 1Password item takes the candidate
    with the most equal values and the pair is flagged `AmbiguousMatch`.
4. Compares each pair. Values are normalized (line endings, surrounding
    whitespace; for field values also case, spaces and dashes; for TOTP the
    base32 secret of an `otpauth://` URI) and compared as SHA-256 digests. A
    1Password field counts as present when its value is in a same-label custom
    field, a native Bitwarden property (card, identity, SSH key, URI) or a
    `label: value` line in the notes. Card expiry and dates are also tried in
    the formats Bitwarden uses.

## Safety

- Read-only: only the commands above run; nothing in either vault changes.
- Everything stays in memory; no temp files. `BW_SESSION` reaches `bw` through
    the environment, never on a command line.
- No value, digest or CLI stdout is printed or written. Findings only say
    "differs" or "missing" and name titles, labels, hosts and counts.
- Every `op`/`bw` call's exit code is checked, with a clear message for a
    1Password approval timeout or dismissal, a signed-out `op`, a locked vault
    or expired `BW_SESSION`, and an unreachable server.

## Limits

- `op` does not output passkeys, so `PasskeyMissing` only fires if a future
    `op` exposes them. The summary prints how many Bitwarden items have a
    passkey; compare that with 1Password's passkey count by hand.
- Password history is not compared.
- A field whose value Bitwarden reformats in a way not covered above is
    reported as `FieldMissing` or `FieldValueDiffers`; check those by hand.
- Matching is by title. Items renamed during the import show up as
    `MissingItem` plus `UnmatchedBitwardenItem`.
