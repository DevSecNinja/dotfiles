#!/bin/bash
# Update Linux system packages and, when installed, Homebrew.

linup() {
    local dry_run=false assume_yes=false manager="" failed=false reply
    local -a privilege=() brew_args=()
    # shellcheck disable=SC2034  # consumed by log.sh
    local LOG_TAG="linup"

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --dry-run | -n) dry_run=true ;;
        --yes | -y) assume_yes=true ;;
        --help | -h)
            printf '%s\n' "Usage: linup [--dry-run|-n] [--yes|-y]" \
                "Update Linux packages and Homebrew, then suggest czu." \
                "  --dry-run, -n  Preview using cached package metadata" \
                "  --yes, -y      Update without confirmation" \
                "  --help, -h     Show this help"
            return 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            return 1
            ;;
        esac
        shift
    done

    if ! command -v log_info >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        . "${HOME}/.config/shell/functions/log.sh" || return 1
    fi

    if [[ "$(uname -s)" != "Linux" ]]; then
        log_error "linup only works on Linux"
        return 1
    fi
    if command -v apt-get >/dev/null 2>&1; then
        manager=apt
    elif command -v dnf >/dev/null 2>&1; then
        manager=dnf
    else
        log_error "Neither APT nor DNF is available"
        return 1
    fi

    if [[ "${dry_run}" == true ]]; then
        log_state "Previewing ${manager} updates using cached metadata"
        if [[ "${manager}" == apt ]]; then
            if ! apt-get -s upgrade; then
                log_error "APT preview failed"
                failed=true
            fi
        else
            local check_status=0
            dnf --cacheonly check-update || check_status=$?
            if [[ "${check_status}" -ne 0 && "${check_status}" -ne 100 ]]; then
                log_error "DNF preview failed"
                failed=true
            fi
        fi
    else
        if [[ "${assume_yes}" != true ]]; then
            if [[ ! -t 0 ]]; then
                log_notice "Non-interactive shell; no updates performed. Use linup --yes to proceed."
                return 0
            fi
            printf 'Update system packages and Homebrew? [y/N] '
            read -r reply || return 1
            if [[ ! "${reply}" =~ ^[Yy]([Ee][Ss])?$ ]]; then
                log_notice "Update cancelled"
                return 0
            fi
        fi
        if [[ "$(id -u)" != 0 ]]; then
            if ! command -v sudo >/dev/null 2>&1; then
                log_error "sudo is required to update system packages"
                return 1
            fi
            privilege=(sudo)
        fi
        log_state "Updating ${manager} packages"
        if [[ "${manager}" == apt ]]; then
            if ! "${privilege[@]}" apt-get update --error-on=any; then
                log_error "APT package list update failed"
                failed=true
            elif ! "${privilege[@]}" apt-get upgrade -y; then
                log_error "APT package upgrade failed"
                failed=true
            fi
        elif ! "${privilege[@]}" dnf upgrade -y; then
            log_error "DNF package upgrade failed"
            failed=true
        fi
    fi

    if command -v brew >/dev/null 2>&1; then
        if ! type brewup >/dev/null 2>&1; then
            # shellcheck source=/dev/null
            . "${HOME}/.config/shell/functions/brewup.sh" || return 1
        fi
        [[ "${dry_run}" == true ]] && brew_args+=(--dry-run)
        [[ "${assume_yes}" == true ]] && brew_args+=(--greedy)
        log_state "Updating Homebrew"
        if ! brewup "${brew_args[@]}"; then
            log_error "Homebrew update failed"
            failed=true
        fi
    else
        log_info "Homebrew is not installed; skipping"
    fi

    if [[ "${failed}" == true ]]; then
        log_error "linup finished with errors"
        return 1
    fi
    if [[ "${dry_run}" != true ]]; then
        log_result "Linux updates complete"
        log_hint "Next: run 'czu' to update and apply your dotfiles"
    fi
}

if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" == "${0}" ]]; then
    linup "$@"
fi
