#!/usr/bin/env bats
# Tests for cdwt (bash/zsh: shell/functions/cdwt.sh, fish: fish/functions/cdwt.fish)

# An inherited GIT_DIR (e.g. from a git hook) would send the fixture commands
# to another repository.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE

setup_file() {
	REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
	export REPO_ROOT
	export SH_FN="${REPO_ROOT}/home/dot_config/shell/functions/cdwt.sh"
	export FISH_FN="${REPO_ROOT}/home/dot_config/fish/functions/cdwt.fish"

	# Physical path, so git's resolved worktree paths match the scanned ones
	# (macOS /var -> /private/var).
	CDWT_BASE="$(cd "$(mktemp -d)" && pwd -P)"
	export CDWT_BASE
	local projects="${CDWT_BASE}/projects" worktrees="${CDWT_BASE}/worktrees"
	mkdir -p "${projects}/notarepo" "${worktrees}"
	for repo in alpha beta; do
		git init -q -b main "${projects}/${repo}"
		git -C "${projects}/${repo}" -c user.name=Test -c user.email=test@example.com \
			-c commit.gpgsign=false commit -q --allow-empty -m init
	done
	git -C "${projects}/alpha" worktree add -q -b feature-one-long "${worktrees}/alpha/folder-one"
	git -C "${projects}/alpha" worktree add -q -b topic-x "${worktrees}/alpha/shared-a"
	git -C "${projects}/alpha" worktree add -q -b topic-y "${worktrees}/alpha/shared-b"
	git -C "${projects}/beta" worktree add -q -b beta-extra "${worktrees}/beta-extra"

	export CDWT_ROOTS="${projects}:${worktrees}:${CDWT_BASE}/missing"
	export CDWT_FZF=0
}

teardown_file() {
	if [ -n "${CDWT_BASE}" ] && [ -d "${CDWT_BASE}" ]; then
		rm -rf "${CDWT_BASE}"
	fi
}

cdwt_bash() {
	run bash -c "source '${SH_FN}'; cdwt \"\$@\" && pwd" _ "$@"
}

cdwt_fish() {
	if ! command -v fish >/dev/null 2>&1; then
		skip "Fish not installed"
	fi
	run fish --no-config -c "source '${FISH_FN}'; cdwt \$argv; and pwd" "$@"
}

@test "cdwt: function files have valid syntax" {
	run bash -n "${SH_FN}"
	[ "$status" -eq 0 ]
	if command -v fish >/dev/null 2>&1; then
		run fish -n "${FISH_FN}"
		[ "$status" -eq 0 ]
	fi
}

@test "cdwt: help option displays usage" {
	cdwt_bash --help
	[ "$status" -eq 0 ]
	[[ "$output" =~ "Usage: cdwt" ]]
}

@test "cdwt: resolves an exact folder name" {
	cdwt_bash folder-one
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt: resolves a branch name whose folder differs" {
	cdwt_bash feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt: resolves a unique prefix and a unique substring, case-insensitively" {
	cdwt_bash FEATURE-one
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]

	cdwt_bash one-lo
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt: prefers an exact match over a prefix match" {
	cdwt_bash beta
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/projects/beta" ]
}

@test "cdwt: lists candidates and fails when several checkouts match" {
	cdwt_bash topic
	[ "$status" -eq 1 ]
	[[ "$output" =~ "matches 2 checkouts" ]]
	[[ "$output" =~ "shared-a" ]]
	[[ "$output" =~ "shared-b" ]]
}

@test "cdwt: fails when nothing matches" {
	cdwt_bash does-not-exist
	[ "$status" -eq 1 ]
	[[ "$output" =~ "no worktree or repository matches" ]]
}

@test "cdwt: resolves branches when the roots hold only linked worktrees" {
	CDWT_ROOTS="${CDWT_BASE}/worktrees" cdwt_bash feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]

	CDWT_ROOTS="${CDWT_BASE}/worktrees" cdwt_fish feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt: completion cache survives between bash completions" {
	run bash -c "source '${SH_FN}'; source '${REPO_ROOT}/home/dot_config/shell/completions.d/cdwt.bash'
		COMP_WORDS=(cdwt feature-); COMP_CWORD=1; _cdwt_completion; first=\"\${COMPREPLY[*]}\"
		_cdwt_entries() { echo called >&2; }
		_cdwt_completion; echo \"\${first}|\${COMPREPLY[*]}\""
	[ "$status" -eq 0 ]
	[ "$output" = "feature-one-long|feature-one-long" ]
}

@test "cdwt: bash completion does not expand names as shell code" {
	local evil="${CDWT_BASE}/evil"
	mkdir -p "${evil}/\$(touch pwned)/.git"
	run env CDWT_ROOTS="${evil}" bash -c "cd '${CDWT_BASE}'; source '${SH_FN}'; source '${REPO_ROOT}/home/dot_config/shell/completions.d/cdwt.bash'
		COMP_WORDS=(cdwt ''); COMP_CWORD=1; _cdwt_completion; printf '%s\n' \"\${COMPREPLY[@]}\""
	rm -rf "${evil}"
	[ "$status" -eq 0 ]
	[ ! -e "${CDWT_BASE}/pwned" ]
	[ "$output" = "\$(touch pwned)" ]
}

@test "cdwt: ignores an inherited GIT_DIR" {
	GIT_DIR="${CDWT_BASE}" cdwt_bash feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]

	GIT_DIR="${CDWT_BASE}" cdwt_fish feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt: a symlinked root does not list a checkout twice" {
	ln -s "${CDWT_BASE}/projects" "${CDWT_BASE}/projects-link"
	CDWT_ROOTS="${CDWT_BASE}/projects-link" cdwt_bash alph
	local bash_status="$status" bash_output="$output"
	CDWT_ROOTS="${CDWT_BASE}/projects-link" cdwt_fish alph
	rm -f "${CDWT_BASE}/projects-link"
	[ "$bash_status" -eq 0 ]
	[ "$bash_output" = "${CDWT_BASE}/projects/alpha" ]
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/projects/alpha" ]
}

# git_spy -> put a git wrapper first on PATH that logs every call to
# ${BATS_TEST_TMPDIR}/git.log before running the real git.
git_spy() {
	local real_git
	real_git="$(command -v git)"
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/git.log"\nexec "%s" "$@"\n' \
		"${BATS_TEST_TMPDIR}" "${real_git}" >"${BATS_TEST_TMPDIR}/bin/git"
	chmod +x "${BATS_TEST_TMPDIR}/bin/git"
	: >"${BATS_TEST_TMPDIR}/git.log"
	export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

@test "cdwt: overlapping roots list and query each repository once" {
	git_spy
	# projects twice, plus their parent, which reaches projects/alpha too.
	local roots="${CDWT_BASE}/projects:${CDWT_BASE}/projects:${CDWT_BASE}"

	CDWT_ROOTS="${roots}" cdwt_bash alpha
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/projects/alpha" ]
	# The exact folder match still takes the fast path: no git at all.
	[ ! -s "${BATS_TEST_TMPDIR}/git.log" ]

	CDWT_ROOTS="${roots}" cdwt_bash feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
	[ "$(grep -c "/projects/alpha worktree list" "${BATS_TEST_TMPDIR}/git.log")" -eq 1 ]

	run env CDWT_ROOTS="${roots}" bash -c "source '${SH_FN}'; cdwt --list"
	[ "$status" -eq 0 ]
	[ -z "$(printf '%s\n' "$output" | awk '{ print $NF }' | sort | uniq -d)" ]

	: >"${BATS_TEST_TMPDIR}/git.log"
	CDWT_ROOTS="${roots}" cdwt_fish feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
	[ "$(grep -c "/projects/alpha worktree list" "${BATS_TEST_TMPDIR}/git.log")" -eq 1 ]
}

# fzf_spy -> put an fzf stand-in first on PATH that records its arguments, one
# per line, in ${BATS_TEST_TMPDIR}/fzf.args and picks the first candidate.
fzf_spy() {
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s/fzf.args"\nhead -n 1\n' \
		"${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/bin/fzf"
	chmod +x "${BATS_TEST_TMPDIR}/bin/fzf"
	export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

@test "cdwt: the fzf picker matches the query literally" {
	fzf_spy
	local entry
	entry="$(printf "it's^\$!|\t-\t/x/it's")"

	run bash -c "source '${SH_FN}'; printf '%s\n' \"\$1\" | _cdwt_pick \"\$2\"" _ "${entry}" "it's^\$!|"
	[ "$status" -eq 0 ]
	[ "$output" = "/x/it's" ]
	grep -qx -- '--no-extended' "${BATS_TEST_TMPDIR}/fzf.args"
	grep -qxF -- "--query=it's^\$!|" "${BATS_TEST_TMPDIR}/fzf.args"

	# Without a query the picker keeps fzf's extended search for typing.
	run bash -c "source '${SH_FN}'; printf '%s\n' \"\$1\" | _cdwt_pick" _ "${entry}"
	[ "$status" -eq 0 ]
	[ "$output" = "/x/it's" ]
	run grep -qx -- '--no-extended' "${BATS_TEST_TMPDIR}/fzf.args"
	[ "$status" -ne 0 ]

	if command -v fish >/dev/null 2>&1; then
		run fish --no-config -c "source '${FISH_FN}'; _cdwt_pick \$argv[2] \$argv[1]" "${entry}" "it's^\$!|"
		[ "$status" -eq 0 ]
		[ "$output" = "/x/it's" ]
		grep -qx -- '--no-extended' "${BATS_TEST_TMPDIR}/fzf.args"
		grep -qxF -- "--query=it's^\$!|" "${BATS_TEST_TMPDIR}/fzf.args"
	fi
}

@test "cdwt: --list shows checkouts with branches and skips non-repos" {
	run bash -c "source '${SH_FN}'; cdwt --list"
	[ "$status" -eq 0 ]
	[ "$(printf '%s\n' "$output" | awk '{ print $1 }' | tr '\n' ' ')" = "alpha beta beta-extra folder-one shared-a shared-b " ]
	[[ "$output" =~ folder-one\ +feature-one-long ]]
}

@test "cdwt: completion names include folders and branches" {
	run bash -c "source '${SH_FN}'; _cdwt_names"
	[ "$status" -eq 0 ]
	[[ "$output" =~ "folder-one" ]]
	[[ "$output" =~ "feature-one-long" ]]
	[[ ! "$output" =~ "notarepo" ]]
}

@test "cdwt: works in zsh" {
	if ! command -v zsh >/dev/null 2>&1; then
		skip "zsh not installed"
	fi
	run zsh -c "source '${SH_FN}'; cdwt feature-one-long && pwd"
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt (fish): resolves a branch name whose folder differs" {
	cdwt_fish feature-one-long
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/worktrees/alpha/folder-one" ]
}

@test "cdwt (fish): prefers an exact match and reports ambiguity" {
	cdwt_fish beta
	[ "$status" -eq 0 ]
	[ "$output" = "${CDWT_BASE}/projects/beta" ]

	cdwt_fish topic
	[ "$status" -eq 1 ]
	[[ "$output" =~ "matches 2 checkouts" ]]
}

@test "cdwt (fish): completion offers branch names" {
	if ! command -v fish >/dev/null 2>&1; then
		skip "Fish not installed"
	fi
	local fish_dir="${REPO_ROOT}/home/dot_config/fish"
	run fish --no-config -c "set -p fish_function_path '${fish_dir}/functions'; set -p fish_complete_path '${fish_dir}/completions'; complete -C 'cdwt feature-'"
	[ "$status" -eq 0 ]
	[[ "$output" =~ "feature-one-long" ]]
}
