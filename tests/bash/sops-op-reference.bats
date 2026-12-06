#!/usr/bin/env bats
# Tests for the optional sopsOpReference chezmoi value: 1Password's "Copy Secret
# Reference" pastes it wrapped in double quotes, which must be stripped once so
# the bash/zsh and fish exports match an unquoted value.

setup() {
	REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
	export REPO_ROOT
	export PATH="${HOME}/.local/bin:${PATH}"
	command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
	TEST_DIR="$(mktemp -d)"
	export TEST_DIR
}

teardown() {
	if [ -n "${TEST_DIR}" ] && [ -d "${TEST_DIR}" ]; then
		rm -rf "${TEST_DIR}"
	fi
}

# _init_config YAML_SCALAR -> render .chezmoi.yaml.tmpl with a pre-existing
# sopsOpReference and print the generated config path.
_init_config() {
	local pre="${TEST_DIR}/pre.yaml" cfg="${TEST_DIR}/cfg.yaml"
	printf 'data:\n  sopsOpReference: %s\n' "${1}" >"${pre}"
	chezmoi --config "${pre}" execute-template --init \
		<"${REPO_ROOT}/home/.chezmoi.yaml.tmpl" >"${cfg}"
	printf '%s\n' "${cfg}"
}

@test "sops-op-reference: strips one surrounding pair of double quotes" {
	local cfg
	cfg="$(_init_config "'\"op://Private/sops-age/password\"'")"
	run grep -F 'sopsOpReference: "op://Private/sops-age/password"' "${cfg}"
	[ "$status" -eq 0 ]
}

@test "sops-op-reference: leaves an unquoted reference unchanged" {
	local cfg
	cfg="$(_init_config '"op://Private/sops-age/password"')"
	run grep -F 'sopsOpReference: "op://Private/sops-age/password"' "${cfg}"
	[ "$status" -eq 0 ]
}

@test "sops-op-reference: keeps a lone unmatched quote" {
	local cfg
	cfg="$(_init_config "'\"op://Private/sops-age/password'")"
	run grep -F 'sopsOpReference: "\"op://Private/sops-age/password"' "${cfg}"
	[ "$status" -eq 0 ]
}

@test "sops-op-reference: quoted and unquoted values export the same in bash and fish" {
	local quoted unquoted tmpl
	quoted="$(_init_config "'\"op://Private/sops-age/password\"'")"
	mv "${quoted}" "${TEST_DIR}/quoted.yaml"
	unquoted="$(_init_config '"op://Private/sops-age/password"')"
	for tmpl in home/dot_config/shell/chezmoi.sh.tmpl home/dot_config/fish/conf.d/chezmoi.fish.tmpl; do
		run chezmoi --config "${TEST_DIR}/quoted.yaml" execute-template <"${REPO_ROOT}/${tmpl}"
		[ "$status" -eq 0 ]
		[[ "$output" == *"SOPS_OP_REFERENCE 'Private/sops-age/password'"* ||
			"$output" == *"SOPS_OP_REFERENCE='Private/sops-age/password'"* ]]
		local quoted_out="$output"
		run chezmoi --config "${unquoted}" execute-template <"${REPO_ROOT}/${tmpl}"
		[ "$status" -eq 0 ]
		[ "$output" = "${quoted_out}" ]
	done
}
