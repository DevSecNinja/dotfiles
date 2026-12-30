#!/usr/bin/env bash
# Minimal stand-in for the consuming repository's scripts/validate-sops-secrets.sh,
# used by SopsSecrets.E2E.Tests.ps1. Usage: validate-sops-secrets.sh <file> VAR [VAR ...]
#
# Decrypts with $SOPS_BIN and checks that every VAR exists and none still holds
# the GENERATE or CHANGE_ME sentinel. Decrypted values are streamed into awk and
# never stored or printed; only variable names are emitted.
set -euo pipefail

target="${1:-}"
shift || true
[[ -n "${target}" && $# -gt 0 ]] || {
    echo "usage: validate-sops-secrets.sh <file> VAR [VAR ...]" >&2
    exit 2
}
[[ -n "${SOPS_BIN:-}" ]] || {
    echo "SOPS_BIN is not set" >&2
    exit 1
}
grep -q '^sops_version=' "${target}" || {
    echo "not a SOPS-encrypted dotenv file: ${target}" >&2
    exit 1
}

if ! report="$("${SOPS_BIN}" decrypt --input-type dotenv --output-type dotenv "${target}" |
    awk -F= '{ name = $1; value = substr($0, length(name) + 2); gsub(/^"|"$/, "", value);
        if (value == "GENERATE" || value == "CHANGE_ME") print "UNRESOLVED:" name; else print "PRESENT:" name }')"; then
    echo "decryption failed for ${target}" >&2
    exit 1
fi

status=0
for variable in "$@"; do
    if grep -qx "UNRESOLVED:${variable}" <<<"${report}"; then
        echo "unresolved placeholder: ${variable}" >&2
        status=1
    elif ! grep -qx "PRESENT:${variable}" <<<"${report}"; then
        echo "missing variable: ${variable}" >&2
        status=1
    fi
done
exit "${status}"
