#!/usr/bin/env bats

setup() {
    export REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
    export HOME="${BATS_TEST_TMPDIR}/home"
    export MOCK_BIN="${BATS_TEST_TMPDIR}/bin"
    export SYSTEM_BIN="${BATS_TEST_TMPDIR}/system-bin"
    export TRACE="${BATS_TEST_TMPDIR}/trace"
    mkdir -p "$MOCK_BIN" "$SYSTEM_BIN" "$HOME/.config/shell/functions"
    ln -s "$REPO_ROOT/home/dot_config/shell/functions/linup.sh" "$HOME/.config/shell/functions/linup.sh"
    ln -s "$REPO_ROOT/home/dot_config/shell/functions/log.sh" "$HOME/.config/shell/functions/log.sh"
    ln -s "$REPO_ROOT/home/dot_config/shell/functions/brewup.sh" "$HOME/.config/shell/functions/brewup.sh"
    export PATH="$MOCK_BIN:$SYSTEM_BIN:/usr/bin:/bin"
    export LOG_COLOR=never
    cat >"$SYSTEM_BIN/apt-get" <<'EOF'
#!/bin/bash
echo "unexpected system apt-get $*" >>"$TRACE"
exit 99
EOF
    cp "$SYSTEM_BIN/apt-get" "$SYSTEM_BIN/dnf"
    chmod +x "$SYSTEM_BIN/apt-get" "$SYSTEM_BIN/dnf"
    cat >"$MOCK_BIN/uname" <<'EOF'
#!/bin/bash
echo "${MOCK_OS:-Linux}"
EOF
    cat >"$MOCK_BIN/id" <<'EOF'
#!/bin/bash
echo "${MOCK_UID:-1000}"
EOF
    cat >"$MOCK_BIN/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >>"$TRACE"
exec "$@"
EOF
    cat >"$MOCK_BIN/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >>"$TRACE"
if [[ "${PARTIAL_APT_FAILURE:-0}" == 1 && "$*" == 'update --error-on=any' ]]; then
    exit 100
fi
[[ "$*" != "${FAIL_APT:-never}" ]]
EOF
    chmod +x "$MOCK_BIN/"*
    source "$HOME/.config/shell/functions/log.sh"
    source "$HOME/.config/shell/functions/linup.sh"
}

make_dnf() {
    rm "$MOCK_BIN/apt-get"
    command() {
        if [[ "$1" == -v && "$2" == apt-get ]]; then
            return 1
        fi
        builtin command "$@"
    }
    cat >"$MOCK_BIN/dnf" <<'EOF'
#!/bin/bash
echo "dnf $*" >>"$TRACE"
exit "${DNF_STATUS:-0}"
EOF
    chmod +x "$MOCK_BIN/dnf"
}

make_brew() {
    cat >"$MOCK_BIN/brew" <<'EOF'
#!/bin/bash
echo "brew $*" >>"$TRACE"
if [[ "$1" == outdated ]]; then
    [[ "${FAIL_BREW_CHECK:-0}" == 1 ]] && exit 1
    [[ $# == 1 ]] && echo package
fi
[[ "$*" != "${FAIL_BREW:-never}" ]]
EOF
    chmod +x "$MOCK_BIN/brew"
}

@test "linup: apt preview and non-interactive run never upgrade" {
    run linup -n
    [ "$status" -eq 0 ]
    grep -Fx 'apt-get -s upgrade' "$TRACE"
    ! grep -E 'sudo|apt-get update|apt-get upgrade' "$TRACE"
    [[ "$output" != *"Next: run 'czu'"* ]]

    : >"$TRACE"
    run linup </dev/null
    [ "$status" -eq 0 ]
    [ ! -s "$TRACE" ]
    [[ "$output" == *"Non-interactive"* ]]
}

@test "linup: yes updates apt and suggests czu without invoking it" {
    czu() { echo called >>"$TRACE"; }
    run linup --yes
    [ "$status" -eq 0 ]
    grep -Fx 'sudo apt-get update --error-on=any' "$TRACE"
    grep -Fx 'sudo apt-get upgrade -y' "$TRACE"
    ! grep -q called "$TRACE"
    [[ "$output" == *"Next: run 'czu'"* ]]
}

@test "linup: journal entries are tagged linup when run from an interactive shell" {
    cat >"$MOCK_BIN/logger" <<'EOF'
#!/bin/bash
echo "logger $*" >>"$TRACE"
EOF
    chmod +x "$MOCK_BIN/logger"
    unset LOG_TAG
    # Called directly, not through `run`, so a leaked global LOG_TAG would be
    # visible in this shell.
    LOG_JOURNAL=always linup -n >/dev/null
    if [[ -n "${LOG_TAG+set}" ]]; then
        echo "LOG_TAG leaked into the calling shell: ${LOG_TAG}" >&2
        return 1
    fi
    grep -q '^logger -t linup ' "$TRACE"
    if grep '^logger ' "$TRACE" | grep -qv '^logger -t linup '; then
        echo "journal entries with another tag:" >&2
        grep '^logger ' "$TRACE" | grep -v '^logger -t linup ' >&2
        return 1
    fi
}

@test "linup: declining the interactive prompt performs no updates" {
    if ! command -v python3 >/dev/null; then
        skip "python3 is required for pseudo-terminal testing"
    fi
    run python3 - "$HOME/.config/shell/functions/linup.sh" <<'PY'
import os
import pty
import sys

pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["bash", sys.argv[1]])
os.write(fd, b"n\n")
while True:
    try:
        if not os.read(fd, 4096):
            break
    except OSError:
        break
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
    [ "$status" -eq 0 ]
    [ ! -s "$TRACE" ]
}

@test "linup: apt failure returns failure and does not upgrade" {
    export FAIL_APT='update --error-on=any'
    run linup --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"APT package list update failed"* ]]
    [[ "$output" != *"Next: run 'czu'"* ]]
    ! grep -q 'apt-get upgrade' "$TRACE"
}

@test "linup: partial APT index failures stop the upgrade" {
    export PARTIAL_APT_FAILURE=1
    run linup -y
    [[ "$status" -ne 0 && "$output" == *"APT package list update failed"* &&
        "$output" != *"Next: run 'czu'"* ]] &&
        grep -Fxq 'sudo apt-get update --error-on=any' "$TRACE" &&
        ! grep -q 'apt-get upgrade' "$TRACE"
}

@test "linup: apt upgrade failures are reported" {
    export FAIL_APT='upgrade -y'
    run linup -y
    [ "$status" -ne 0 ]
    [[ "$output" == *"APT package upgrade failed"* ]]
    [[ "$output" != *"Next: run 'czu'"* ]]
}

@test "linup: DNF preview accepts updates available and rejects errors" {
    make_dnf
    export DNF_STATUS=100
    run linup -n
    [ "$status" -eq 0 ]
    grep -Fx 'dnf --cacheonly check-update' "$TRACE"
    export DNF_STATUS=1
    run linup -n
    [ "$status" -ne 0 ]
    [[ "$output" == *"DNF preview failed"* ]]
}

@test "linup: DNF root upgrade does not use sudo and reports errors" {
    make_dnf
    export MOCK_UID=0
    run linup -y
    [ "$status" -eq 0 ]
    grep -Fx 'dnf upgrade -y' "$TRACE"
    ! grep -q sudo "$TRACE"
    export DNF_STATUS=1
    run linup -y
    [ "$status" -ne 0 ]
    [[ "$output" == *"DNF package upgrade failed"* ]]
}

@test "linup: Homebrew preview and failures propagate" {
    make_brew
    run linup -n
    [ "$status" -eq 0 ]
    [[ "$output" == *"Would update package lists with: brew update"* ]]
    ! grep -E '^brew (update|upgrade|cleanup)' "$TRACE"
    export FAIL_BREW='upgrade --cask'
    run linup -y
    [ "$status" -ne 0 ]
    [[ "$output" == *"Homebrew update failed"* ]]
    [[ "$output" != *"Next: run 'czu'"* ]]
    export FAIL_BREW_CHECK=1
    run linup -n
    [ "$status" -ne 0 ]
}

@test "linup: refreshes Homebrew even when no packages are currently outdated" {
    cat >"$MOCK_BIN/brew" <<'EOF'
#!/bin/bash
echo "brew $*" >>"$TRACE"
exit 0
EOF
    chmod +x "$MOCK_BIN/brew"
    run linup -y
    [ "$status" -eq 0 ]
    grep -Fx 'brew update' "$TRACE"
    : >"$TRACE"
    run linup -n
    [ "$status" -eq 0 ]
    [[ "$output" == *"Would update package lists with: brew update"* ]]
    ! grep -Fxq 'brew update' "$TRACE"
}

@test "linup: rejects unsupported platforms, missing managers and options" {
    export MOCK_OS=Darwin
    run linup -y
    [ "$status" -ne 0 ]
    export MOCK_OS=Linux
    rm "$MOCK_BIN/apt-get"
    command() {
        if [[ "$1" == -v && ( "$2" == apt-get || "$2" == dnf ) ]]; then
            return 1
        fi
        builtin command "$@"
    }
    run linup -y
    [ "$status" -ne 0 ]
    run linup --invalid
    [ "$status" -ne 0 ]
}

@test "linup: standalone Bash and sourced Zsh and Fish wrappers expose the command" {
    run bash "$HOME/.config/shell/functions/linup.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage: linup"* ]]
    make_brew
    if command -v zsh >/dev/null; then
        run zsh -c 'source "$HOME/.config/shell/functions/brewup.sh"; source "$HOME/.config/shell/functions/linup.sh"; linup -n'
        [ "$status" -eq 0 ]
    fi
    if [ -x /opt/homebrew/bin/fish ]; then
        run /opt/homebrew/bin/fish --no-config -c "source '$REPO_ROOT/home/dot_config/fish/config.fish'; linup -n"
        [ "$status" -eq 0 ]
    elif command -v fish >/dev/null; then
        run fish --no-config -c "source '$REPO_ROOT/home/dot_config/fish/config.fish'; linup -n"
        [ "$status" -eq 0 ]
    fi
}
