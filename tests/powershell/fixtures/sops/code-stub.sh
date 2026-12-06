#!/usr/bin/env bash
# Test-only fake of `code --wait <file>`, used by SopsSecrets.E2E.Tests.ps1 as the
# SOPS editor. Behaviour comes from $EDITOR_STUB_ACTION:
#   append  add NEW_KEY=$EDITOR_STUB_VALUE to the file
#   none    leave the file unchanged
#   fail    exit non-zero without touching the file
#   malformed  append a line that is not KEY=value (sops then quotes it in its error)
# The edited path and whether it held decrypted content are logged to
# $EDITOR_STUB_LOG; the content itself is never logged.
set -euo pipefail

file="${!#}"
if command -v cygpath >/dev/null 2>&1; then
    unix_file="$(cygpath -u "${file}")"
else
    unix_file="${file}"
fi

if [[ -n "${EDITOR_STUB_LOG:-}" ]]; then
    plaintext="no"
    grep -q '^API_TOKEN=tok-' "${unix_file}" && plaintext="yes"
    printf 'path=%s | plaintext=%s\n' "${file}" "${plaintext}" >>"${EDITOR_STUB_LOG}"
fi

case "${EDITOR_STUB_ACTION:-none}" in
append) printf 'NEW_KEY=%s\n' "${EDITOR_STUB_VALUE:-new-value}" >>"${unix_file}" ;;
none) ;;
fail) exit 1 ;;
malformed)
    # First call writes a bad line; sops then offers to re-open the editor (stdin is at
    # EOF here, so it does so immediately). The second call repairs the file.
    if [[ -f "${EDITOR_STUB_LOG}.repaired" ]]; then
        : # already repaired
    elif grep -q '^not a dotenv line' "${unix_file}"; then
        grep -v '^not a dotenv line' "${unix_file}" >"${unix_file}.tmp" && mv "${unix_file}.tmp" "${unix_file}"
        : >"${EDITOR_STUB_LOG}.repaired"
    else
        printf 'not a dotenv line %s\n' "${EDITOR_STUB_VALUE:-new-value}" >>"${unix_file}"
    fi
    ;;
*)
    echo "editor stub: unknown action" >&2
    exit 99
    ;;
esac
