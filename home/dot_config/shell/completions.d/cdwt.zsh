#!/bin/zsh
# shellcheck disable=SC1071
# Zsh completion for `cdwt` (from functions/cdwt.sh).
# Completes worktree/repository folder names and branch names.

_cdwt() {
	local -a names
	if ((CURRENT == 2)); then
		if [[ ${words[CURRENT]} == -* ]]; then
			compadd -- --list --help
		elif ((${+functions[_cdwt_names_refresh]})); then
			# Refresh in this shell (not a subshell) so the 30s cache persists.
			_cdwt_names_refresh
			names=("${(@f)_CDWT_NAMES_CACHE}")
			_describe -t worktrees 'worktree or branch' names
		fi
	fi
}

# `compdef` is provided by `compinit`, which (per ~/.zshrc) runs *after* this
# file is sourced from config.zsh. Register immediately if available, else
# defer registration until the first prompt (after compinit has run).
if ((${+functions[compdef]})); then
	compdef _cdwt cdwt
else
	autoload -Uz add-zsh-hook
	_cdwt_register_compdef() {
		if ((${+functions[compdef]})); then
			compdef _cdwt cdwt
			add-zsh-hook -d precmd _cdwt_register_compdef
			unfunction _cdwt_register_compdef
		fi
	}
	add-zsh-hook precmd _cdwt_register_compdef
fi
