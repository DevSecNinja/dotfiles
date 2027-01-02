# 🔧 Customization

## Personal Information

On first run, Chezmoi will prompt for:

- **Name** — Used in Git commits.
- **Email** — Used in Git commits.

To re-enter this information:

```bash
chezmoi init --data=false
```

## Installation Modes

The repository supports two installation modes:

- **Light mode** (servers, CI, codespaces) — Essential tools only.
- **Full mode** (dev servers, workstations) — Full development tooling
    including Task and mise.

On Windows, Microsoft Surface Laptop models always have the hardware power
button set to **Do nothing** for both AC and battery power, preventing an
accidental press next to Delete from suspending or shutting down the computer.

The mode is auto-detected based on:

- Hostname patterns (`SVL*DEV*` = full, `SVL*` = light).
- Environment (Codespaces, devcontainer, CI = light).
- Default = full mode.

To change modes:

```bash
chezmoi init --data=false
```

### Optional macOS packages

The macOS package lists in `home/.chezmoidata/packages.yaml` support optional
Homebrew formulas, casks, and App Store apps. Xcode is optional in full mode.
The installer offers missing optional packages on an interactive terminal and
skips them in non-interactive runs. Explicit declines are remembered on that
Mac under `${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/optional-packages`.

To reconsider declined packages or review packages skipped in a non-interactive
run, use `~/.local/bin/dotfiles-optional-packages`. This only offers optional
packages and does not rerun other installs or removals.

## Common Commands

```bash
# Check what changes would be applied
chezmoi diff

# Apply changes
chezmoi apply

# Edit a file
chezmoi edit ~/.vimrc

# Add a new file
chezmoi add ~/.config/myapp/config.yaml

# Update from repository
chezmoi update

# View Chezmoi data (name, email, OS info)
chezmoi data

# Verify all managed files
chezmoi verify
```

## Updating everything at once

`chezmoi update && chezmoi init && chezmoi apply` is the usual dance after a
change lands. The `chezmoi-up` helper does it for you, in every shell:

| Shell      | Command          | Alias                                     |
| ---------- | ---------------- | ----------------------------------------- |
| Bash / Zsh | `chezmoi-up`     | `czu`, `czup`                             |
| fish       | `chezmoi_up`     | `czu`, `czup`                             |
| PowerShell | `Update-Chezmoi` | `chezmoi-up`, `chezmoi_up`, `czu`, `czup` |

Before those steps it checks which branch the source repository is on, then
runs three steps and **stops at the first failure**, so a failed pull can never
be followed by an apply of half-updated source:

0. **Branch guard** — `chezmoi update` pulls whichever branch is checked out,
    so a feature branch you forgot about would be applied to the machine
    silently. When the source repo is not on its default branch you get a
    warning and an offer to switch and pull. See
    [Branch guard](#branch-guard) below.
1. `chezmoi update --apply=false` — pull the source repo only. Applying here
    would use the _old_ config, which breaks when the pull introduces a
    template variable your current config does not have yet.
2. `chezmoi init` — **only when the config template actually changed.** It
    compares the SHA256 chezmoi recorded in its `configState` bucket (the same
    data behind its _"config file template has changed"_ warning) with the
    template on disk. When it skips, it says so; when the state cannot be read
    it re-inits anyway, since a redundant init is harmless and a skipped one is
    not.
3. `chezmoi apply` — apply with the freshly generated config.

Pass `--force-init` (`-ForceInit` in PowerShell) to regenerate the config even
when the template is unchanged.

On Linux, `linup` updates APT or DNF packages and runs `brewup` if Homebrew
is installed. It asks for confirmation before making changes; `linup --yes`
is suitable for unattended runs. `linup --dry-run` previews using cached
package metadata without refreshing it. APT upgrades do not include packages
that require a full upgrade. APT updates require support for `--error-on=any`
(available in Debian 11 and Ubuntu 21.04 onward); older versions fail safely
instead of upgrading against potentially stale indexes. The command does not
restart the machine.

After a successful `linup`, `macup`, or `winup`, a suggestion reminds you to
run `czu` separately. Those commands do not update or apply dotfiles themselves.
Existing automatic package upgrades during chezmoi apply remain unchanged.

```console
$ czu
==> Pulling the source repository
==> Config template unchanged, skipping chezmoi init
==> Applying
✓ Dotfiles are up to date
```

### Branch guard

When the source repository is on another branch, `czu` says so and offers to
put it back:

```console
$ czu
! Source repository is on 'feat/new-aliases', not 'main'.
! chezmoi update pulls whichever branch is checked out.
Switch to 'main' and pull? [y/N] y
==> Switching to 'main'
==> Pulling the source repository
```

Declining is fine — working on a branch is a legitimate way to test dotfiles
changes, so the run continues either way. The guard never switches a branch
with uncommitted changes; it tells you to commit or stash first and carries on
where you are. Pulls use `--ff-only`, so it will never create a merge commit in
your dotfiles behind your back.

Non-interactive shells answer "no" automatically, so scripts and CI are warned
but never blocked.

| Variable                         | Effect                                                            |
| -------------------------------- | ----------------------------------------------------------------- |
| `CHEZMOI_UP_BRANCH`              | Expected branch (default: the repo's default branch, else `main`) |
| `CHEZMOI_UP_SKIP_BRANCH_CHECK=1` | Skip the guard entirely                                           |
| `CHEZMOI_UP_ASSUME_YES=1`        | Switch without asking                                             |
| `CHEZMOI_UP_ASSUME_NO=1`         | Never switch, even on a TTY                                       |

## System info at shell startup

Both shells print a `fastfetch` banner when you open an interactive session:
fish via `fish_greeting`, PowerShell via the profile. fastfetch is installed by
the dotfiles (apt/brew on Unix, `Fastfetch-cli.Fastfetch` via winget on
Windows), and when it is missing the banner is simply skipped — a light install
stays quiet.

The PowerShell side runs it behind a timeout, because a fetch tool can hang on a
hardware probe (the GPU query on Snapdragon X, for instance) and would otherwise
freeze the whole profile load while ignoring Ctrl+C. If that happens you get a
notice instead of a hung shell:

```console
(fastfetch timed out after 5.0s; skipping)
```

Set `FASTFETCH_TIMEOUT_MS` to tune the limit (default 5000).

The module list lives in `~/.config/fastfetch/config.jsonc`. One deviation from
the defaults is worth knowing about: the `Host` line is formatted as `{name}`
only, because fastfetch otherwise appends the product version — on OEM hardware
that is a long firmware/SKU string such as `124I:00108T:000M:...` that pushes the
useful part off the line.

On WSL the `Disk` module also skips read-only mounts, which hides the kernel
headers image at `/usr/src/linux-headers-*` (it always reads 100% full). Other
systems keep the default so a read-only root, such as macOS's sealed system
volume, stays visible.

### Extra status lines

The banner carries a few extra lines that only appear when they have something
to say — fastfetch hides a module entirely when it prints nothing, so a healthy
machine stays clean:

```console
Updates: 📦 6 update(s) available (winget) · checked 5m ago
Reboot: 🔄 Reboot required — linux-image-generic
Ansible: ✅ ansible-pull OK · ran 5m ago · next in 25m
```

`Updates` works everywhere: apt/dnf/pacman/zypper/apk on Linux, brew on macOS,
winget on Windows. `Reboot` and `Ansible` are Linux-only.

Counting updates is far too slow to do while you wait for a prompt (a winget
query takes tens of seconds), so nothing is ever computed on the login path.
Instead the numbers come from a small cache that is refreshed in the background:
the banner shows the previous result instantly while a fresh one is computed for
the next login.

| Platform    | Cache                              | Filled by                                                                    |
| ----------- | ---------------------------------- | ---------------------------------------------------------------------------- |
| Linux/macOS | `~/.cache/fastfetch-status/`       | `~/.config/fastfetch/status.sh`, which self-spawns its own refresh           |
| Windows     | `%LOCALAPPDATA%\fastfetch-status\` | `~/.config/fastfetch/status.ps1`, spawned detached by the PowerShell profile |

On Windows fastfetch reads the cache with `cmd /c type` rather than starting
PowerShell, which keeps the line free (a few milliseconds).

The `checked 5m ago` part is deliberately not stored in the cache — that would
freeze it until the next hourly refresh. Each section is kept twice: a source
file holding the moment as an absolute timestamp, and the rendered line the
banner shows. Expanding one into the other is pure arithmetic and happens on
every shell start, so the age is always correct when you read it.

Refresh by hand — useful right after installing updates:

```bash
~/.config/fastfetch/status.sh refresh        # Linux/macOS
```

```powershell
~/.config/fastfetch/status.ps1 refresh       # Windows
```

| Variable                     | Effect                                                   |
| ---------------------------- | -------------------------------------------------------- |
| `FASTFETCH_STATUS_TTL`       | Cache lifetime in seconds (default 3600)                 |
| `FASTFETCH_STATUS_DISABLE=1` | Print no status lines at all                             |
| `FASTFETCH_STATUS_CACHE_DIR` | Override the cache directory (Windows; testing)          |
| `ANSIBLE_PULL_WORKDIR`       | ansible-pull checkout (default `/var/lib/ansible/local`) |

### A quiet PowerShell startup

fastfetch already reports the shell version and everything else worth knowing,
so the noise around it is turned off rather than printed twice:

- `PowerShell 7.6.4` and `Loading personal and system profiles took 1513ms.` are
    printed by pwsh itself, before and after the profile runs. They cannot be
    suppressed from `profile.ps1`, so the Windows Terminal PowerShell profile is
    launched as `pwsh.exe -NoLogo -NoProfileLoadTime` instead (set by
    `run_onchange_set-windows-terminal-powershell-args.ps1`).
- The dotfiles' own `[OK] PowerShell Profile Loaded` and `Type 'aliases'` lines
    are skipped whenever the fastfetch banner rendered. On a light install without
    fastfetch they stay, so an interactive shell still confirms the profile loaded.

## Projects folder and Dev Drive

Interactive shells `cd` into your projects folder at startup (unless the shell
was launched from VS Code, or you're already somewhere under a path containing
`projects`).

On Windows the folder is resolved by `Get-ProjectsPath` in the order below, so a
[Dev Drive](https://learn.microsoft.com/en-us/windows/dev-drive/) — a ReFS
volume tuned for developer workloads — wins over the user profile:

1. `$env:PROJECTS_PATH`, when set.
2. `<Dev Drive>\projects`, when a Dev Drive has one (for example `D:\projects`).
3. `%USERPROFILE%\projects`.

`run_once_before_00-setup.ps1` creates the folder on the Dev Drive when one is
present, so a fresh machine with a Dev Drive gets `D:\projects` instead of
`%USERPROFILE%\projects`.

!!! note "How the Dev Drive is detected"

    `fsutil devdrv query` is the authoritative check, but it needs an elevated
    shell — unusable from a profile. Fixed, ready ReFS volumes are used as the
    heuristic instead. If that guesses wrong (a plain ReFS data volume, or
    several Dev Drives), pin the right one with `$env:DEV_DRIVE`, or skip
    detection entirely with `$env:PROJECTS_PATH`.

The Linux/macOS shell configs (`fish`, `bash`, `zsh`) always use
`$HOME/projects`; Dev Drive is a Windows-only feature.

### Jump to a worktree: `cdwt`

`cdwt <name>` changes directory to a git worktree (or repository) by its
**branch name or its folder name**. Coding agents often create worktrees whose
folder differs from the branch, for example the folder
`copilot-worktrees\truenas-apps\devsecninja-didactic-broccoli` holding the
branch `devsecninja-openclaw-trek-read-only`; both names work.

| Shell      | Command                                  | Alias  |
| ---------- | ---------------------------------------- | ------ |
| Bash / Zsh | `cdwt`                                   |        |
| fish       | `cdwt`                                   |        |
| PowerShell | `Set-LocationWorktree`                   | `cdwt` |
| PowerShell | `Get-ProjectWorktree` (list, as objects) |        |

```console
$ cdwt devsecninja-openclaw-trek-read-only   # by branch
$ cdwt devsecninja-didactic-broccoli         # by folder
$ cdwt openclaw-trek                         # unique prefix or substring
$ cdwt --list                                # everything cdwt knows (cdwt -List in PowerShell)
```

Matching is case-insensitive: an exact folder or branch match wins, then a
unique prefix, then a unique substring. When several checkouts match they are
listed, or offered in [fzf](https://github.com/junegunn/fzf) when it is
installed and the shell is interactive (set `CDWT_FZF=0` to turn the picker
off). Names tab-complete in every shell.

It looks one or two levels deep under these roots, skipping any that don't
exist. Override them with `CDWT_ROOTS` (`:`-separated, `;` on Windows):

| Platform                     | Default roots                                                               |
| ---------------------------- | --------------------------------------------------------------------------- |
| Windows (PowerShell)         | `Get-ProjectsPath` and its `copilot-worktrees` subfolder                    |
| WSL (bash, zsh, fish)        | `/mnt/d/projects`, `/mnt/d/projects/copilot-worktrees`, plus the Linux ones |
| Linux and macOS (all shells) | `~/projects`, `~/projects/copilot-worktrees`                                |

Relative roots are resolved against the current directory. bash, zsh and fish
also resolve symlinked roots, so the same checkout is never listed twice.

A plain folder scan runs first, and an exact folder-name match changes
directory without running git. Otherwise `git worktree list --porcelain` runs
in parallel, once per repository that has linked worktrees (including
repositories outside the roots whose worktrees are inside them). In WSL, bash,
zsh and fish query repositories on `/mnt/<drive>` with `git.exe` when it is on
the `PATH`, which is roughly ten times faster than Linux git across the Windows
mount. They fall back to Linux git when `git.exe` can't read a worktree.
PowerShell on Linux or in WSL always uses `git` and the Linux default roots.

## Windows package caches

Chezmoi configures `NUGET_PACKAGES`, `UV_CACHE_DIR`, `npm_config_cache` and
`PIP_CACHE_DIR` as persistent user environment variables when a Dev Drive exists.
The first detected drive hosts `packages\<username>\nuget`, `uv`, `npm` and
`pip`. Detection uses the same fixed ReFS heuristic and `DEV_DRIVE` override
as the projects folder. Machines without a Dev Drive are unchanged.

The native `run_onchange_35-set-package-caches.ps1` setup creates the directories
and updates only environment variables. It does not delete existing caches.
Reapplying is idempotent; after adding a Dev Drive later, run
`Set-DevDrivePackageCache` explicitly. Restart terminals, IDEs and other
package-manager hosts so they inherit the new user variables. Command-line
options can still override them; for uv, pip and npm, configuration files
cannot override these variables.

Chezmoi runs a warning-only quick health check during Windows applies, at most
once per day. It compares user and current-process environment values, records
bounded snapshots of the four Dev Drive caches and their former C: locations,
and reports old-cache files that changed since their previous observation. Its
state is stored in `%LOCALAPPDATA%\dotfiles\package-cache-health.json`, with a
companion `.lock` file, outside the managed dotfiles. A complete scan establishes
the comparison baseline. An incomplete first scan is not treated as one, so the
next complete scan only establishes it and cannot report previously unseen
files as new growth. Changes to files observed in both scans can still be reported.
Only one check runs at a time. An apply skips with a warning if another check
is running; an on-demand check reports an error so it can be retried.
If `LOCALAPPDATA` is missing, the check cannot take its state lock and fails
without running; chezmoi warns and continues.
Changing the selected cache path also establishes a fresh baseline rather than
reusing activity from the previous drive.
The check does not follow reparse points in cache roots, their ancestors, or
scanned entries. A detected or uninspectable Dev Drive path is reported as
unsafe, and its effective query and probe are skipped or invalidated. An
incomplete scan cannot rule out links in entries it did not inspect.
Partial scans report recent writes they observed, but report activity as unknown
when they find no recent writes; they never infer inactivity from an incomplete
snapshot. The check retains observed metadata up to the entry limit, or the size
of previously retained history if larger. If that history must be reset,
activity can remain unknown until the uncertain window ages out or a later
organic change is observed.

The full on-demand check queries each installed manager from the current
directory, so project-local settings are included, and runs a bounded
functional probe when its effective cache matches the Dev Drive target. Use
`-Quick` to skip manager commands and registry probes while still refreshing
the bounded activity baseline. Quick mode uses a two-second overall snapshot
budget and a 2,000-entry cap per cache; the full check defaults to a 10-second
snapshot budget and a 20,000-entry cap. Pass `-BudgetMilliseconds` or
`-EntryLimit` to tune either mode. Full probes are separately bounded and can
take longer while contacting package registries.

```powershell
Test-DevDrivePackageCache | Format-List
Test-DevDrivePackageCache -Quick
```

Full probes contact the package managers' configured registries, restore one
pinned NuGet package, fetch one npm version record, and download one pinned
Python wheel with pip and uv. They run from the caller's current directory, with
temporary project/output files in a child workspace there, so project-local
manager configuration remains in scope. For NuGet, the check evaluates inherited
`RestorePackagesPath` settings and does not override the restore destination.
Project-specific properties and command-line overrides outside the probe can
still differ; inspect the old-cache observations for those builds. The probes
do not install packages into the project or run downloaded package code.
Probe downloads may populate the normal
caches; their latest observed activity is reported separately as
`DriveProbeLastActivityUtc` and `OldCacheProbeLastActivityUtc`, without resetting
ordinary cache inactivity. When a recent probe write is the only observed
activity, `DriveActivityStatus` reports `InactiveProbeWritesObserved` rather
than treating the cache as organically active. Temporary workspaces are removed
afterward; cleanup failures produce a warning. A probe that times out, cannot
reach its registry, or lacks cache evidence reports `ProbeCommandStatus` separately from
`ProbeCacheEvidenceStatus`; `ProbeStatus` is `CacheUnverified` when the command
succeeds but a package-specific cache hit cannot be confirmed. Evidence is
specific to each pinned probe, not the mere presence of unrelated files. The
before and after snapshots cover each manager's effective-path query and probe,
including failed queries, so their writes are not counted as organic activity.
An exception preserves earlier observations and marks the affected window unknown.
For pip, a cached wheel is required; cached metadata alone is not sufficient.

Activity is based on cache-file write timestamps and changes since each file was
last observed; a confirmed metadata change counts as activity at observation time
even when the file retains an old write timestamp. Windows last-access
timestamps are not reliable enough to use. Read-only use cannot be inferred.
Caches with no observed writes for 30 days are marked as cleanup candidates,
never removed automatically. Recent timestamps in the old C: directories are
reported separately from changes since the last scan, because retained files
can predate the check.
Probe-window file changes are reported only when both bounded snapshots are
complete. Otherwise their location is unknown; complete before/after changes
may include writes from other processes running concurrently with the probe.
After an incomplete probe snapshot, the next complete scan establishes a new
baseline without classifying those writes as organic. Activity remains unknown
until the uncertain window ages out or a later organic change is observed.
Timed-out commands are stopped with their child process tree; a failure to
confirm termination is reported as an error rather than a normal timeout result.
The same deadline also bounds output reads, including when a child keeps a
stream open after its parent exits. If a probe errors, completed observations
are saved and the failed probe window is marked unknown.
If the state file cannot be saved, completed diagnostics are still returned with
`StateSaveStatus = 'Failed'` and an explicit error; the check does not imply the
baseline or throttle timestamp was persisted.

Set the user environment variable `DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS`
to adjust the apply-time interval (default `24`). Set it to `0` to disable the
apply-time check; the on-demand command remains available. For example:

```powershell
[Environment]::SetEnvironmentVariable('DOTFILES_PACKAGE_CACHE_CHECK_INTERVAL_HOURS', '72', 'User')
```

To preserve cached downloads and reclaim space, close builds and package managers,
then run `Set-DevDrivePackageCache -Migrate` in PowerShell. Each default cache
requires typing `MOVE` before robocopy moves files and removes copied originals.
Declining leaves that cache intact. Only `.nuget\packages`, `uv\cache`,
`npm-cache` and `pip\Cache` are considered; NuGet configuration, credentials and
uv-installed tools are not moved. Custom cache locations are not migrated.
Junctions and symbolic links are excluded; a linked source or parent is rejected.
Failures are reported without retries and can leave files in both locations.
Rerun after resolving locks or disk errors. No elevation is required.

Cargo and Gradle homes include tools and configuration, not just caches.
They and Maven JVM options are intentionally not changed by this cache-only setup.

## Windows PATH

On Windows, the setup adds `%OneDrive%\Portable Programs` to the user-scope
PATH when the folder exists, so it survives reboots and is available to GUI
apps. The PowerShell profile also adds the same folder to the current session
when OneDrive is configured.

## Windows personalization

On Windows, `run_onchange_40-set-current-user-personalization.ps1` applies the
opinionated settings below to the invoking user's profile without elevation:

| Preference                     | Applied value                                             | Evidence/source                                                                                                                                                                                  | Normal alternative or reversal                                                                         |
| ------------------------------ | --------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------ |
| App and Windows theme          | Dark (`AppsUseLightTheme=0`, `SystemUsesLightTheme=0`)    | Grade 3: related [Microsoft theme guidance](https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/apply-windows-themes), but the registry mappings are community-documented           | Choose Light in Settings > Personalization > Colors, delete the values, or set both to `1`             |
| Lock-screen Spotlight overlays | Off (`RotatingLockScreenOverlayEnabled=0`)                | Grade 3: [Microsoft Community mapping](https://learn.microsoft.com/en-us/answers/questions/3180457/turn-off-windows-spotlight-fun-facts)                                                         | Re-enable lock-screen tips, delete the value, or set it to `1`                                         |
| Task View button               | Hidden (`ShowTaskViewButton=0`)                           | Grade 1: [Windows 11 settings reference](https://learn.microsoft.com/en-us/windows/apps/develop/settings/settings-windows-11)                                                                    | Enable Task view in taskbar settings, delete the value, or set it to `1`                               |
| Taskbar search                 | Hidden (`SearchboxTaskbarMode=0`)                         | Grade 2: modes correspond to the [Windows 11 settings reference](https://learn.microsoft.com/en-us/windows/apps/develop/settings/settings-windows-11), but this value is not a documented policy | Select Search box in taskbar settings, delete the value, or set it to `3`                              |
| Taskbar battery percentage     | Shown (`IsBatteryPercentageEnabled=1`)                    | Grade 3: [community-documented Windows 11 preference](https://www.elevenforum.com/t/enable-or-disable-show-battery-percentage-on-taskbar-in-windows-11.32691/)                                   | Turn off Battery percentage in Settings > System > Power & battery, delete the value, or set it to `0` |
| File-name extensions           | Shown (`HideFileExt=0`)                                   | Grade 3: exact registry mapping is unverified                                                                                                                                                    | Clear File Explorer's File name extensions option, delete the value, or set it to `1`                  |
| Hidden files and folders       | Shown (`Hidden=1`)                                        | Grade 3: exact registry mapping is unverified                                                                                                                                                    | Clear File Explorer's Hidden items option, delete the value, or set it to `2`                          |
| Desktop background             | Windows Spotlight (`BackgroundType=3`)                    | Grade 3: Spotlight is documented in the [settings reference](https://learn.microsoft.com/en-us/windows/apps/develop/settings/settings-windows-11), but the registry mirror is best-effort        | Choose another background, delete the value, or set image mode (`1`)                                   |
| Regional format                | Dutch (Netherlands), `nl-NL`                              | Grade 1: [`Set-Culture`](https://learn.microsoft.com/en-us/powershell/module/international/set-culture)                                                                                          | Select another regional format or run `Set-Culture -CultureInfo en-US`                                 |
| Home location                  | Netherlands, GeoID `176`                                  | Grade 1: [`Set-WinHomeLocation`](https://learn.microsoft.com/en-us/powershell/module/international/set-winhomelocation)                                                                          | Select another country or run `Set-WinHomeLocation -GeoId 244` for the US                              |
| Languages and keyboards        | `en-US`, then `nl-NL`; both US-International (`00020409`) | Grade 1: [`Set-WinUserLanguageList`](https://learn.microsoft.com/en-us/powershell/module/international/set-winuserlanguagelist)                                                                  | Edit Language & region settings or run `Set-WinUserLanguageList en-US -Force`                          |
| Number and CSV separators      | Decimal `.`, thousands `,`, list `,`                      | Grade 2: [Windows locale constants](https://learn.microsoft.com/en-us/windows/win32/intl/locale-custom-constants) document the fields; registry behavior is vendor-observed                      | Restore Dutch defaults: decimal `,`, thousands `.`, list `;`                                           |

The script checks exact desired state before every change and preserves
unrelated registry values. It intentionally replaces the input-language list
with the two entries above. Number separators are applied after `Set-Culture`,
which rewrites `HKCU\Control Panel\International` and otherwise restores the
Dutch defaults. The decimal symbol is restored first because Windows will not
allow the decimal and list separators to match. All registry writes are limited
to `HKEY_CURRENT_USER`.

The battery percentage appears next to the taskbar battery icon on supported
Windows 11 builds (24H2 build 26100.7019 / 25H2 build 26200.7019 or later, with
the feature available). Older builds and devices without a battery retain the
preference without displaying a percentage. If the taskbar does not refresh
immediately, sign out and back in; setup does not force-restart Explorer.

The executable settings table in the script carries the same descriptions,
rationales, citations, evidence grades, and reversal guidance next to each
desired value. Tests require those fields for every applied registry setting so
this audit context cannot silently drift away from the implementation.

## Windows Night Light

On Windows, `run_onchange_41-set-night-light.ps1` enables Night Light on a
sunset-to-sunrise schedule at strength `50`. Pass `-Strength` (0-100) to the
script to use a different intensity.

Night Light has no supported configuration API. Windows persists it as two
`REG_BINARY` CloudStore values under `HKEY_CURRENT_USER`:

| Value                                                                                                                         | Contents                                                                       |
| ----------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| `...\default$windows.data.bluelightreduction.settings\windows.data.bluelightreduction.settings`                               | Schedule mode, colour temperature, schedule times, cached sunset/sunrise times |
| `...\default$windows.data.bluelightreduction.bluelightreductionstate\windows.data.bluelightreduction.bluelightreductionstate` | Whether Night Light is currently on                                            |

Both are [Microsoft Bond CompactBinary v1][bond] payloads inside a CloudStore
envelope. The script implements just enough of that codec to decode the
existing blobs, change the fields it owns, and re-encode them, so unrelated
data (notably the sunset/sunrise times Windows computes from your location) is
preserved byte for byte. Evidence grade 3: the format is
[reverse-engineered and community-documented][fmt], not a Microsoft contract.

Schedule mode is encoded by field presence rather than a value: field `0`
(`schedule_enabled`) is set to `true` and field `10` (`set_hours_mode`) is
omitted, which is how Windows represents "Sunset to sunrise". Strength maps
linearly onto colour temperature, where `0` is 6500 K (no effect) and `100` is
1200 K, so strength `50` stores 3850 K.

The state value is derived rather than forced: the script turns Night Light on
only when the current time falls inside the cached sunset-to-sunrise window,
matching what Windows itself would have done. All writes stay in
`HKEY_CURRENT_USER` and the script is idempotent — a second run reports zero
changes.

On a machine where Night Light has never been used the two values do not exist
yet. Rather than failing the apply, the script seeds them. Sunset and sunrise
are deliberately left unset in that case: Windows derives them from the machine
location, and seeding them would only risk storing wrong times. Until Windows
computes them, the solar window is unknown and Night Light is left off.

Reversal: open Settings > System > Display > Night light and turn it off, or
delete the two registry values above and sign out.

[bond]: https://github.com/microsoft/bond
[fmt]: https://github.com/kvnxiao/win-nightlight-cli/blob/main/docs/nightlight-registry-format.md

## Learn More

- [Chezmoi documentation](https://www.chezmoi.io/user-guide/command-overview/)
- [Fish shell documentation](https://fishshell.com/docs/current/)
- [Chezmoi template reference](https://www.chezmoi.io/reference/templates/)
