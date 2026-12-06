#!/usr/bin/env bash
# Test-only fake of the 1Password CLI, used by SopsSecrets.E2E.Tests.ps1.
#
# Only `op run --env-file=<file> -- <command> [args...]` is faked: every
# NAME=op://... line of the env file is resolved from the test-only map in
# $OP_STUB_MAP (one "<reference> <value>" pair per line), exported, and the
# command is exec'd. Any other subcommand or an unknown reference fails loudly.
# The stub never prints references or values.
set -euo pipefail

fail() {
    printf 'op stub: %s\n' "$1" >&2
    exit 99
}

[[ "${1:-}" == "run" ]] || fail "unsupported subcommand; only 'run' is faked"
shift

envfile=""
while (($#)); do
    case "$1" in
    --env-file=*)
        envfile="${1#--env-file=}"
        shift
        ;;
    --)
        shift
        break
        ;;
    *) fail "unsupported option" ;;
    esac
done

[[ -n "${envfile}" ]] || fail "--env-file is required"
(($#)) || fail "no command given"
[[ -n "${OP_STUB_MAP:-}" && -f "${OP_STUB_MAP}" ]] || fail "OP_STUB_MAP is not set to a file"

if command -v cygpath >/dev/null 2>&1; then
    envfile="$(cygpath -u "${envfile}")"
fi
[[ -f "${envfile}" ]] || fail "env file does not exist"

if [[ -n "${OP_STUB_LOG:-}" ]]; then
    keycmd="unset"
    [[ -z "${SOPS_AGE_KEY_CMD+x}" ]] || keycmd="set"
    printf 'run %s | key_cmd=%s | args=%s\n' "$(basename "$1")" "${keycmd}" "${*:2}" >>"${OP_STUB_LOG}"
fi

declare -a exports=()
while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -n "${line}" ]] || continue
    name="${line%%=*}"
    value="${line#*=}"
    value="${value%\"}"
    value="${value#\"}"
    if [[ "${value}" == op://* ]]; then
        resolved=""
        while IFS=' ' read -r ref secret || [[ -n "${ref}" ]]; do
            if [[ "${ref}" == "${value}" ]]; then
                resolved="${secret}"
                break
            fi
        done <"${OP_STUB_MAP}"
        [[ -n "${resolved}" ]] || fail "unresolved reference for ${name}"
        value="${resolved}"
    fi
    exports+=("${name}=${value}")
done <"${envfile}"

for entry in "${exports[@]}"; do
    export "${entry?}"
done

exec "$@"
