#!/usr/bin/env bash
# Test-only fake of `code --wait <file>`, used by SopsSecrets.E2E.Tests.ps1 as the
# SOPS editor. Behaviour comes from $EDITOR_STUB_ACTION:
#   append  add NEW_KEY=$EDITOR_STUB_VALUE to the file
#   none    leave the file unchanged
#   fail    exit non-zero without touching the file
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
*)
    echo "editor stub: unknown action" >&2
    exit 99
    ;;
esac
