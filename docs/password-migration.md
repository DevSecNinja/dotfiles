# 🔀 Password manager migration pre-check

`Test-PasswordMigration` (in the `DotfilesHelpers` PowerShell module) reads
1Password with the `op` CLI and lists every item that a migration to
Bitwarden or Apple Passwords will reject or strip. Run it **before** you
migrate. Neither Credential Exchange nor Apple's CSV import explains what
went wrong, and a failed or partial import is hard to untangle afterwards.

The check is read-only. Values are only measured (byte length, URL scheme,
field count), never printed or written to disk, and nothing in 1Password is
changed.

## Usage

```powershell
# Bitwarden and Apple Passwords (Credential Exchange), all vaults
Test-PasswordMigration | Format-Table Target, Severity, Title, Vault, Rule, Detail -AutoSize

# Only the CSV route into Apple Passwords, one vault, errors only
Test-PasswordMigration -Target ApplePasswordsCsv -Vault Private | Where-Object Severity -eq 'Error'

# Keep the findings for a closer look (titles and rule text only, no secrets)
$findings = Test-PasswordMigration -Target Bitwarden, ApplePasswords, ApplePasswordsCsv
$findings | Group-Object Title | Sort-Object Count -Descending
```

| Parameter         | Purpose                                                                                                                      |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `-Target`         | `Bitwarden`, `ApplePasswords`, `ApplePasswordsCsv`. Default: first two.                                                      |
| `-Vault`          | Vault names or ids. Default: every vault the signed-in account can see. A name shared by two vaults is refused; pass the id. |
| `-ExcludeArchive` | Skip archived items. By default they are checked: the 1Password Credential Exchange export includes them.                    |
| `-TimeoutSeconds` | Per `op` call, including time to approve the prompt. Default 600.                                                            |
| `-NoSummary`      | Skip the count per target and rule printed at the end.                                                                       |

Each finding has `Target`, `Severity`, `Title`, `Vault`, `Category`, `State`
(`ACTIVE` or `ARCHIVED`), `Rule`, `Detail` and `ItemId`. Severity means:

- **Error**: the import fails, or the item is not transferred at all.
- **Warning**: the item arrives, but data on it is lost.
- **Info**: undocumented behaviour. Test these items after the import.

### How it reads 1Password

1. `op --version` (must be 2.x) and `op vault list --format json`. The first
    call that needs your account triggers the 1Password approval prompt; the
    rest reuse it.
2. Per vault, `op item list --vault <id> --include-archive --format json`
    piped into one `op item get - --include-archive --format json`, so every
    item is read in a single batch. Archived items are included because the
    phone export (Credential Exchange) includes them too.
3. Every call's exit code and output are checked. A failed call stops the
    run with op's error message and a hint (approval timed out or dismissed,
    not signed in, unknown vault). Error messages never quote op's output,
    which contains item JSON.

Everything stays in process memory: no temp files are written.

### What it cannot see

- **Passkeys.** `op item get` does not output passkeys, so items with a
    passkey are not flagged. Check them in the 1Password app before using the
    CSV route, which cannot carry them.
- **Password history** is not in `op` output either.
- **Shared vault membership** and Watchtower data are out of scope.

## Targets and rules

The rules live in `$script:PasswordMigrationTargets` at the top of
`home/dot_config/powershell/modules/DotfilesHelpers/Public/PasswordMigration.ps1`,
one table per target with its sources. Update the limits there.

### `Bitwarden`: 1Password for iOS Credential Exchange into Bitwarden

The Bitwarden server rejects the **whole** import with an unlogged HTTP 400
when one encrypted value is longer than its `[EncryptedStringLength]`
attribute ([bitwarden/ios#3017](https://github.com/bitwarden/ios/issues/3017)).
Limits are on the encrypted string, so the checker converts them to the
largest UTF-8 plaintext that fits:

| Bitwarden field                                            | Encrypted limit | Max plaintext bytes |
| ---------------------------------------------------------- | --------------: | ------------------: |
| Item name, login username, TOTP, custom field name         |           1,000 |                 687 |
| Card and identity fields, SSH key fingerprint              |           1,000 |                 687 |
| Login password, custom field value, SSH public/private key |           5,000 |               3,695 |
| Notes, each website (URI)                                  |          10,000 |               7,439 |

Source: [bitwarden/server v2026.11.3](https://github.com/bitwarden/server/tree/v2026.11.3/src/Api/Vault/Models)
(`Request/CipherRequestModel.cs`, `CipherLoginModel.cs`,
`CipherFieldModel.cs`, `CipherSSHKeyModel.cs`, `CipherCardModel.cs`,
`CipherIdentityModel.cs`). Passkey sub-fields are limited to 1,000 too, but
`op` does not expose passkeys.

The conversion assumes an EncString of type 2: `2.` + base64 IV (24 chars) +
`|` + base64 AES-CBC ciphertext + `|` + base64 MAC (44 chars). PKCS#7 padding
rounds the plaintext up to the next 16-byte block. Bytes, not characters,
count: a note of 3,720 accented characters is 7,440 bytes and fails.

Values above 94% of the maximum (notes over 6,992 bytes, secrets and custom
fields over 3,473) are reported as **Field near limit** (Warning): the owner's
import test found about 7,000 and 3,500 bytes safe. When an oversized or
near-limit value looks like base64 or PEM data, typically a PFX or
certificate pasted into a custom field, the finding suggests moving it to a
file attachment instead (attach it in Bitwarden after the import: Credential
Exchange does not carry files).

Fields outside a login's username, password, first one-time password and
notes are checked as custom fields (name and value), except the built-in
SSH key, card and identity fields (including passport, driver's license and
social security number items), matched by their 1Password field ids.

The first one-time password of any item is measured the way Bitwarden
stores it: its
importer rebuilds an `otpauth://totp/<issuer>:<account>?secret=...` URI,
with the label percent-encoded and the secret re-encoded as Base32
([bitwarden/sdk-internal `totp.rs`](https://github.com/bitwarden/sdk-internal/blob/a5379a25c137501629e3424de76a2c560473a8e3/crates/bitwarden-vault/src/totp.rs)).
A raw 680-character secret fits the limit, but the URI around it does not.
The checker derives issuer and account from 1Password's value; if
1Password's export fills them differently, the stored length can differ a
little.

Besides the length limits, the client-side importer
([bitwarden/sdk-internal `cxf/import.rs`](https://github.com/bitwarden/sdk-internal/blob/a5379a25c137501629e3424de76a2c560473a8e3/crates/bitwarden-exporters/src/cxf/import.rs))
silently drops or skips some data. In the owner's test, 2,103 of 2,104 items
arrived and one was skipped without a reason. These are flagged too:

| Rule                             | Severity | Why                                                                                                |
| -------------------------------- | -------- | -------------------------------------------------------------------------------------------------- |
| Field too long                   | Error    | One oversized value fails the whole import (HTTP 400).                                             |
| Item skipped by importer         | Error    | Only file attachments (e.g. a Document item), no content, or an SSH key type it can't convert.     |
| Field near limit                 | Warning  | Within 6% of the limit; measured as safe-but-tight in a real import.                               |
| File attachments dropped         | Warning  | The importer has no file support.                                                                  |
| SSH key dropped                  | Warning  | An SSH key type it can't convert; the item's notes and other fields still arrive as a Secure Note. |
| Extra one-time passwords dropped | Info     | Only the first TOTP of an item is kept.                                                            |
| Archived item imported as active | Info     | The export includes archived items; Bitwarden does not keep the archive state.                     |

### `ApplePasswords`: 1Password for iOS Credential Exchange into Apple Passwords

| Rule                        | Severity | Why                                                                                               |
| --------------------------- | -------- | ------------------------------------------------------------------------------------------------- |
| Item type not supported     | Warning  | Apple Passwords stores passwords, passkeys, codes and Wi-Fi; no documented import of other types. |
| Custom fields dropped       | Warning  | Apple Passwords has no custom fields.                                                             |
| File attachments dropped    | Warning  | Apple Passwords has no attachments.                                                               |
| Extra websites dropped      | Info     | Transfer of additional websites is undocumented.                                                  |
| No website URL              | Info     | 1Password for iOS before 8.12.4 failed the export on empty websites.                              |
| Website is not http(s)      | Info     | App URLs, bare hosts and IPs: untested, not proven to fail.                                       |
| Multiple one-time passwords | Info     | A Passwords entry holds one verification code.                                                    |

### `ApplePasswordsCsv`: 1Password desktop CSV into Apple Passwords

| Rule                        | Severity | Why                                                                                         |
| --------------------------- | -------- | ------------------------------------------------------------------------------------------- |
| Item type not supported     | Error    | 1Password's CSV export only contains Login and Password items.                              |
| Custom fields dropped       | Warning  | Not in 1Password's CSV.                                                                     |
| File attachments dropped    | Warning  | Not in 1Password's CSV.                                                                     |
| Extra websites dropped      | Warning  | The CSV has one website column.                                                             |
| Passkey not transferred     | Warning  | Desktop exports do not include passkeys (only flagged if `op` shows one).                   |
| Multiple one-time passwords | Warning  | The CSV has one `OTPAuth` column.                                                           |
| No website URL              | Warning  | Apple documents importing passwords "for websites and apps"; rows without one are untested. |
| Website is not http(s)      | Info     | Untested, not proven to fail.                                                               |
| One-time password via CSV   | Info     | Apple documents `OTPAuth` for its export; import is not promised.                           |
| Duplicate website           | Info     | Anecdotal: later rows sharing a website were skipped.                                       |

## Apple Passwords import requirements (research, January 2027)

### Routes

1. **Credential Exchange from 1Password for iOS/iPadOS** (recommended). Needs
    iOS or iPadOS 26 or later and a current 1Password 8. In 1Password:
    account icon > **Settings** > **Advanced** > **Start Export**, then pick
    **Passwords**. Items stay in 1Password. This is the only route that
    carries passkeys. ([1Password](https://support.1password.com/export/),
    [walkthrough](https://rmondello.com/2026/09/07/switching-password-managers-2026/))
    - 1Password for iOS 8.12.4 fixed export failures on empty or incomplete
        website addresses; 8.12.46 fixed future creation dates on exported
        items. ([8.12.4](https://releases.1password.com/ios/stable/8.12.4/),
        [8.12.46](https://releases.1password.com/ios/stable/8.12.46/))
    - Whether the export is per account or per vault, or lets you pick
        items, is not documented. A community report describes an account-wide
        export. ([community](https://www.1password.community/1password-at-home-31/how-to-migrate-1password-vaults-to-bitwarden-folders-with-passkeys-using-ios-26-cxp-25016))
    - 1Password's **desktop** apps do not export passkeys, so don't count on
        a Mac-to-Passwords transfer for them.
2. **CSV import.** Export CSV from 1Password 8 on Mac, Windows or Linux, then
    import it in Passwords on Mac (**File** > **Import Passwords from File**)
    or in iCloud Passwords for Windows (**Add** > **Import Passwords**).
    ([Mac](https://support.apple.com/guide/passwords/mchl2f1a184c/mac),
    [Windows](https://support.apple.com/guide/icloud-windows/icwdd81d02c4/icloud))
3. **Safari import on iPhone** (Settings > Apps > Safari > Import) takes a
    CSV or ZIP from another password manager; it is a file route like CSV.
    ([Apple](https://support.apple.com/guide/iphone/import-passwords-iph984b8ac1f/ios))

### What each route carries

| 1Password item or field         | iOS Credential Exchange      | Desktop CSV                   |
| ------------------------------- | ---------------------------- | ----------------------------- |
| Login username and password     | Carried                      | Carried                       |
| Passkey                         | Carried                      | Dropped                       |
| One-time password (TOTP)        | Carried; check the codes     | Exported; import undocumented |
| Notes on a login                | Carried                      | Exported; import untested     |
| Additional websites             | Unknown                      | Dropped (primary only)        |
| Custom fields, extra sections   | Unknown; no Apple equivalent | Dropped                       |
| Secure notes, cards, identities | Unknown; no Apple equivalent | Dropped                       |
| SSH keys, API credentials, etc. | Unknown; no Apple equivalent | Dropped                       |
| Documents, file attachments     | Unknown; no Apple equivalent | Dropped                       |
| Wi-Fi (Wireless Router)         | Unknown                      | Dropped                       |

"Unknown" means neither Apple nor 1Password documents it. Apple's
`ASImportableCredential` API can represent more types (cards, SSH keys,
Wi-Fi, notes, custom fields), but that is not a list of what the Passwords
app keeps. ([Apple](https://developer.apple.com/documentation/authenticationservices/asimportablecredential),
[FIDO CXF](https://fidoalliance.org/specs/cx/cxf-v1.0-ps-errata-20260309.html))
Passwords does show Wi-Fi networks the device joined, which is not the
same as importing a 1Password Wi-Fi item.

### CSV format

- 1Password 8 writes `Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes`
    and includes only Login and Password items; it leaves out custom fields
    (including security questions and backup codes), linked items and linked
    apps. ([1Password](https://support.1password.com/export/))
- Safari's own export uses `Title,URL,Username,Password,Notes,OTPAuth`, with
    `OTPAuth` as an `otpauth://` URI. Apple documents this for export, not as
    the required import header.
    ([Apple](https://developer.apple.com/documentation/safariservices/importing-data-exported-from-safari))
- **Not documented by Apple:** required columns, whether a website is required
    per row, encoding, multiline notes, and any length or item-count limits.
    Use UTF-8 and standard CSV quoting.
- **Duplicates:** imported passwords do not replace ones already in Passwords.
    How Apple matches duplicates is not documented. One developer reports that
    later rows sharing a website were skipped even with different usernames.
    ([report](https://github.com/0xCharlie7/apple-passwords-duplicate-import-fix))
- **Failures:** Apple says you "can review any passwords that couldn't be
    imported" at the end of the import. Apple documents no log of them, so
    read that list before closing the window.

### Limits

Apple documents no maximum note length, password length or item count for
Passwords or iCloud Keychain. The checker therefore flags no Apple length
limits; long notes and values are only a Bitwarden problem.

### After the import

Compare item counts per category between 1Password and the target, try a few
passwords, live verification codes and passkeys, and keep 1Password until
you are satisfied. Delete any CSV export as soon as the import is done: it is
unencrypted.

## Tests

`tests/powershell/PasswordMigration.Tests.ps1` mocks every `op` call with
fixture JSON in `tests/powershell/fixtures/password-migration/` (no real vault
data) and covers each rule, the summary, the read-only call pattern, and the
error paths (approval timeout, unknown vault, missing items, invalid JSON,
op 1.x). It also asserts that a sentinel secret in the fixtures never reaches
the output. The process wrapper is tested against the running PowerShell
executable for stdin, stdout, stderr, exit codes and the timeout.
