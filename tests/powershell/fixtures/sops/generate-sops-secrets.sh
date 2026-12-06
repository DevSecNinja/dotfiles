#!/usr/bin/env bash
# Minimal stand-in for the consuming repository's scripts/generate-sops-secrets.sh,
# used by SopsSecrets.E2E.Tests.ps1. Usage: generate-sops-secrets.sh <file> NAME=BYTES ...
#
# Replaces every listed variable whose value is the GENERATE sentinel with random
# hex of the requested size, written back through `sops set`. Existing values are
# left alone. Values are never printed.
set -euo pipefail

target="${1:-}"
shift || true
[[ -n "${target}" && $# -gt 0 ]] || {
    echo "usage: generate-sops-secrets.sh <file> NAME=BYTES ..." >&2
    exit 2
}
[[ -n "${SOPS_BIN:-}" ]] || {
    echo "SOPS_BIN is not set" >&2
    exit 1
}

pending="$("${SOPS_BIN}" decrypt --input-type dotenv --output-type dotenv "${target}" |
    awk -F= '{ name = $1; value = substr($0, length(name) + 2); gsub(/^"|"$/, "", value); if (value == "GENERATE") print name }')"

for spec in "$@"; do
    name="${spec%%=*}"
    bytes="${spec#*=}"
    grep -qx "${name}" <<<"${pending}" || continue
    value="$(head -c "${bytes}" /dev/urandom | od -An -tx1 | tr -d ' \n')"
    printf '"%s"' "${value}" |
        "${SOPS_BIN}" set --value-stdin --input-type dotenv --output-type dotenv "${target}" "[\"${name}\"]"
done
