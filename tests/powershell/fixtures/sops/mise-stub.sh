#!/usr/bin/env bash
# Test-only fake of mise, used by SopsSecrets.E2E.Tests.ps1.
# Only `mise which sops` is faked; it prints $MISE_STUB_SOPS.
set -euo pipefail

if [[ "${1:-}" == "which" && "${2:-}" == "sops" && -n "${MISE_STUB_SOPS:-}" ]]; then
    printf '%s\n' "${MISE_STUB_SOPS}"
    exit 0
fi

printf 'mise stub: unsupported invocation\n' >&2
exit 99
