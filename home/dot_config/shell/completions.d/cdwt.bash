#!/bin/bash
# Bash completion for `cdwt` (from functions/cdwt.sh).
# Completes worktree/repository folder names and branch names.

_cdwt_completion() {
  local cur
  cur="${COMP_WORDS[COMP_CWORD]}"

  if [[ "${cur}" == -* ]]; then
    # shellcheck disable=SC2207
    COMPREPLY=($(compgen -W "--list --help" -- "${cur}"))
    return 0
  fi

  if [[ ${COMP_CWORD} -eq 1 ]] && declare -F _cdwt_names_refresh >/dev/null; then
    # Refresh in this shell (not a subshell) so the 30s cache persists.
    _cdwt_names_refresh
    # Filter literally: `compgen -W` would expand $(...) in folder/branch names.
    local name
    COMPREPLY=()
    while IFS= read -r name; do
      if [[ -n "${name}" && "${name}" == "${cur}"* ]]; then
        COMPREPLY+=("${name}")
      fi
    done <<<"${_CDWT_NAMES_CACHE}"
  fi
}

complete -F _cdwt_completion cdwt
