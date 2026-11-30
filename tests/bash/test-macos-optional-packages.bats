#!/usr/bin/env bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export TEST_ROOT="$BATS_TEST_TMPDIR"
    PYTHON_BIN="$(command -v python3)"
    case "$PYTHON_BIN" in
        */mise/shims/*) PYTHON_BIN="$(mise which python)" ;;
    esac
    export PYTHON_BIN
    CHEZMOI_BIN="$(command -v chezmoi)"
    case "$CHEZMOI_BIN" in
        */mise/shims/*) CHEZMOI_BIN="$(mise which chezmoi)" ;;
    esac
    export CALLS="$TEST_ROOT/calls" INVENTORY="$TEST_ROOT/inventory"
    export PATH="$TEST_ROOT/bin:$PATH"
    export DOTFILES_OPTIONAL_ONLY=1
    mkdir -p "$TEST_ROOT/home" "$TEST_ROOT/bin"
    : >"$CALLS"
    : >"$INVENTORY"
    printf '{}\n' >"$TEST_ROOT/config.json"
    cat >"$TEST_ROOT/override.json" <<'JSON'
{
  "chezmoi": {"os": "darwin"},
  "installType": "full",
  "useYubiKey": false,
  "codespaces": false,
  "devcontainer": false,
  "packages": {"darwin": {"brew": {
    "formulas": {"optional": {"light": [], "full": []}},
    "cask": {"optional": {"light": [], "full": []}},
    "app-store": {"optional": {"light": [], "full": [{"name": "Xcode", "id": 497799835}]}}
  }}}
}
JSON
    cat >"$TEST_ROOT/bin/mas" <<'SH'
#!/bin/bash
printf 'mas %s\n' "$*" >>"$CALLS"
case "$1" in
    list) cat "$INVENTORY" ;;
    install) exit "${INSTALL_STATUS:-0}" ;;
esac
SH
    cat >"$TEST_ROOT/bin/brew" <<'SH'
#!/bin/bash
printf 'brew %s\n' "$*" >>"$CALLS"
case "$1" in
    list)
        [ "${QUERY_FAIL:-0}" = 0 ] || exit 1
        cat "$INVENTORY"
        case " $* " in *" --versions "*) [ -s "$INVENTORY" ] ;; esac
        ;;
    info)
        [ "${INFO_FAIL:-0}" = 0 ] || exit 1
        if [ -n "${METADATA:-}" ]; then
            printf '%s\n' "$METADATA"
        else
            printf '%s\n' '{"casks":[{"token":"1password-cli","conflicts_with":{"cask":["1password-cli@beta"]}}]}'
        fi
        ;;
    install) exit "${INSTALL_STATUS:-0}" ;;
esac
SH
    chmod +x "$TEST_ROOT/bin/mas" "$TEST_ROOT/bin/brew"
    render_script
    export HOME="$TEST_ROOT/home" XDG_STATE_HOME="$TEST_ROOT/state"
}

render_script() {
    "$CHEZMOI_BIN" execute-template --source "$REPO_ROOT" --config "$TEST_ROOT/config.json" --cache "$TEST_ROOT/cache" \
        --override-data-file "$TEST_ROOT/override.json" --file \
        "$REPO_ROOT/home/.chezmoiscripts/linux/run_onchange_10-install-packages.sh.tmpl" >"$TEST_ROOT/rendered.sh"
    sed '/^# Check if running with sudo privileges/,$ d' "$TEST_ROOT/rendered.sh" >"$TEST_ROOT/helpers.sh"
}

tty_run() {
    "$PYTHON_BIN" - "${2:-$TEST_ROOT/rendered.sh}" "$1" <<'PY'
import errno
import os
import pty
import select
import sys

pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", sys.argv[1]])
os.write(fd, (sys.argv[2] + "\n").encode())
while True:
    ready, _, _ = select.select([fd], [], [], 10)
    if not ready:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        sys.exit(124)
    try:
        chunk = os.read(fd, 4096)
    except OSError as exc:
        if exc.errno == errno.EIO:
            break
        raise
    if not chunk:
        break
    sys.stdout.buffer.write(chunk)
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
}

@test "non-interactive optional apps are skipped without recording a decline" {
    run bash "$TEST_ROOT/rendered.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Optional Xcode skipped"* ]]
    [ ! -d "$XDG_STATE_HOME" ]
    ! grep -q '^mas install' "$CALLS"
}

@test "declines are remembered and explicit reconsideration can install" {
    run tty_run n
    [ "$status" -eq 0 ]
    [[ "$output" == *"Declined optional Xcode"* ]]
    run tty_run y
    [ "$status" -eq 0 ]
    [[ "$output" != *"Install optional Xcode?"* ]]
    ! grep -q '^mas install' "$CALLS"
    export DOTFILES_OPTIONAL_RECONSIDER=1
    run tty_run y
    [ "$status" -eq 0 ]
    grep -Fx 'mas install 497799835' "$CALLS"
}

@test "an installed optional app is not offered" {
    printf '497799835 Xcode (1)\n' >"$INVENTORY"
    run tty_run n
    [ "$status" -eq 0 ]
    [[ "$output" != *"Install optional Xcode?"* ]]
}

@test "failed optional installation remains retryable" {
    export INSTALL_STATUS=1
    run tty_run y
    [ "$status" -ne 0 ]
    [[ "$output" == *"Failed to install Xcode"* ]]
    [ ! -d "$XDG_STATE_HOME" ]
}

@test "failure to save a decline is reported" {
    mkdir -p "$XDG_STATE_HOME"
    : >"$XDG_STATE_HOME/dotfiles"
    run tty_run n
    [ "$status" -ne 0 ]
    [[ "$output" == *"Could not save the choice for Xcode"* ]]
}

@test "cask metadata recognizes only explicitly conflicting installed casks" {
    printf '1password-cli@beta\n' >"$INVENTORY"
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied 1password-cli' _ "$TEST_ROOT/helpers.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"satisfied by installed cask"* ]]
    printf 'vendor/tap/1password-cli@beta\n' >"$INVENTORY"
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied 1password-cli' _ "$TEST_ROOT/helpers.sh"
    [ "$status" -eq 1 ]
}

@test "cask inventory and metadata failures are not treated as absence" {
    export QUERY_FAIL=1
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied 1password-cli' _ "$TEST_ROOT/helpers.sh"
    [ "$status" -eq 2 ]
    export QUERY_FAIL=0 INFO_FAIL=1
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied 1password-cli' _ "$TEST_ROOT/helpers.sh"
    [ "$status" -eq 2 ]
    export INFO_FAIL=0 METADATA='{"casks":[{"token":"broken","conflicts_with":{"cask":"invalid"}}]}'
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied 1password-cli' _ "$TEST_ROOT/helpers.sh"
    [ "$status" -eq 2 ]
}

@test "installed GitHub Copilot cask does not invoke brew install" {
    printf 'homebrew/cask/copilot-cli\n' >"$INVENTORY"
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_install_cask_quiet copilot-cli' _ "$TEST_ROOT/helpers.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already installed"* ]]
    ! grep -q '^brew install' "$CALLS"
}

@test "official cask selectors match only the same installed cask" {
    for installed in copilot-cli homebrew/cask/copilot-cli; do
        printf '%s\n' "$installed" >"$INVENTORY"
        for requested in copilot-cli homebrew/cask/copilot-cli; do
            : >"$CALLS"
            run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_install_cask_quiet "$2"' _ "$TEST_ROOT/helpers.sh" "$requested"
            [ "$status" -eq 0 ]
            [[ "$output" == *"already installed"* ]]
            ! grep -Eq '^brew (info|install)' "$CALLS"
        done
    done
    printf 'vendor/tap/copilot-cli\n' >"$INVENTORY"
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied "$2"' _ "$TEST_ROOT/helpers.sh" homebrew/cask/copilot-cli
    [ "$status" -eq 1 ]
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied "$2"' _ "$TEST_ROOT/helpers.sh" vendor/tap/copilot-cli
    [ "$status" -eq 0 ]
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied "$2"' _ "$TEST_ROOT/helpers.sh" vendor/other/copilot-cli
    [ "$status" -eq 1 ]
}

@test "official cask prefixes in conflict metadata match installed variants" {
    printf '1password-cli@beta\n' >"$INVENTORY"
    export METADATA='{"casks":[{"token":"1password-cli","conflicts_with":{"cask":["homebrew/cask/1password-cli@beta"]}}]}'
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; brew_cask_satisfied "$2"' _ "$TEST_ROOT/helpers.sh" homebrew/cask/1password-cli
    [ "$status" -eq 0 ]
    [[ "$output" == *"satisfied by installed cask"* ]]
}

@test "official optional formula selectors match only the same installed formula" {
    for installed in wget homebrew/core/wget; do
        printf '%s\n' "$installed" >"$INVENTORY"
        for requested in wget homebrew/core/wget; do
            run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; optional_package formula "$2" "$2"' _ "$TEST_ROOT/helpers.sh" "$requested"
            [ "$status" -eq 0 ]
            [[ "$output" != *"Optional "* ]]
        done
    done
    printf 'vendor/tap/wget\n' >"$INVENTORY"
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; optional_package formula "$2" "$2"' _ "$TEST_ROOT/helpers.sh" homebrew/core/wget
    [ "$status" -eq 0 ]
    [[ "$output" == *"Optional homebrew/core/wget skipped"* ]]
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; optional_package formula "$2" "$2"' _ "$TEST_ROOT/helpers.sh" vendor/tap/wget
    [ "$status" -eq 0 ]
    [[ "$output" != *"Optional "* ]]
    run bash -c 'unset DOTFILES_OPTIONAL_ONLY; source "$1"; optional_package formula "$2" "$2"' _ "$TEST_ROOT/helpers.sh" vendor/other/wget
    [ "$status" -eq 0 ]
    [[ "$output" == *"Optional vendor/other/wget skipped"* ]]
}

@test "rendered manifest installs Copilot as a cask and removes VMware Fusion" {
    grep -Fx 'brew_install_cask_quiet "copilot-cli"' "$TEST_ROOT/rendered.sh"
    ! grep -Fx 'brew_install_quiet "copilot-cli"' "$TEST_ROOT/rendered.sh"
    grep -Fx 'uninstall_package brew-cask "vmware-fusion" || exit 1' "$TEST_ROOT/rendered.sh"
    ! grep -q '1450038993' "$TEST_ROOT/rendered.sh"
}

@test "optional formulas and casks use their respective managers" {
    jq '.packages.darwin.brew.formulas.optional.full = ["example"] |
        .packages.darwin.brew.cask.optional.full = ["1password-cli"]' \
        "$TEST_ROOT/override.json" >"$TEST_ROOT/new.json"
    mv "$TEST_ROOT/new.json" "$TEST_ROOT/override.json"
    render_script
    run tty_run $'y\ny\nn'
    [ "$status" -eq 0 ]
    grep -Fx 'brew install --formula example' "$CALLS"
    grep -Fx 'brew install --cask 1password-cli' "$CALLS"
    ! grep -q '^mas install' "$CALLS"
}

@test "full-mode optional packages are not offered in light mode" {
    jq '.installType = "light"' "$TEST_ROOT/override.json" >"$TEST_ROOT/new.json"
    mv "$TEST_ROOT/new.json" "$TEST_ROOT/override.json"
    render_script
    run tty_run y
    [ "$status" -eq 0 ]
    [[ "$output" != *"Install optional Xcode?"* ]]
}

@test "optional packages cannot also be declared for removal" {
    jq '.packages.darwin.brew["app-store"].uninstall = [{"name":"Xcode","id":497799835}]' \
        "$TEST_ROOT/override.json" >"$TEST_ROOT/new.json"
    mv "$TEST_ROOT/new.json" "$TEST_ROOT/override.json"
    run "$CHEZMOI_BIN" execute-template --source "$REPO_ROOT" --config "$TEST_ROOT/config.json" \
        --cache "$TEST_ROOT/cache" --override-data-file "$TEST_ROOT/override.json" --file \
        "$REPO_ROOT/home/.chezmoiscripts/linux/run_onchange_10-install-packages.sh.tmpl"
    [ "$status" -ne 0 ]
    [[ "$output" == *"listed for both installation and uninstall"* ]]
}

@test "the reconsideration command only offers optional packages" {
    run tty_run n
    [ "$status" -eq 0 ]
    mkdir -p "$HOME/.config/shell/functions"
    cp "$REPO_ROOT/home/dot_config/shell/functions/log.sh" "$HOME/.config/shell/functions/log.sh"
    cat >"$TEST_ROOT/bin/chezmoi" <<'SH'
#!/bin/bash
case "$1" in
    source-path) printf '%s\n' "$TEST_ROOT" ;;
    execute-template) cat "$TEST_ROOT/rendered.sh" ;;
    *) exit 1 ;;
esac
SH
    chmod +x "$TEST_ROOT/bin/chezmoi"
    run tty_run y "$REPO_ROOT/home/dot_local/bin/executable_dotfiles-optional-packages"
    [ "$status" -eq 0 ]
    grep -Fx 'mas install 497799835' "$CALLS"
    ! grep -q '^brew uninstall' "$CALLS"
}
