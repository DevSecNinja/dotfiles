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

  if [[ ${COMP_CWORD} -eq 1 ]] && declare -F _cdwt_names >/dev/null; then
    local IFS=$'\n'
    # shellcheck disable=SC2207
    COMPREPLY=($(compgen -W "$(_cdwt_names)" -- "${cur}"))
  fi
}

complete -F _cdwt_completion cdwt
