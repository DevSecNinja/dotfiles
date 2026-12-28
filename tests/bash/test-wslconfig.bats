#!/usr/bin/env bats

# Test ~/.wslconfig rendering: hosts listed in dot_wslconfig.tmpl get the
# larger shared-WSL profile, every other machine keeps the 4 GB default.

setup() {
	REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
	export REPO_ROOT
	export PATH="${HOME}/.local/bin:${PATH}"
	WSLCONFIG_TEMPLATE="$REPO_ROOT/home/dot_wslconfig.tmpl"

	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed"
	fi
}

render_for_host() {
	chezmoi execute-template \
		--source "$REPO_ROOT/home" \
		--override-data "{\"chezmoi\":{\"hostname\":\"$1\"}}" \
		--file "$WSLCONFIG_TEMPLATE"
}

@test "wslconfig: other hosts keep the 4 GB default" {
	run render_for_host "SOMEOTHERPC"
	[ "$status" -eq 0 ]
	[[ "$output" == *"memory=4GB"* ]]
	[[ "$output" == *"sparseVhd=true"* ]]
	[[ "$output" != *"processors="* ]]
	[[ "$output" != *"autoMemoryReclaim"* ]]
}

@test "wslconfig: shared-WSL host gets the larger profile, matched case-insensitively" {
	run render_for_host "wswpriv01"
	[ "$status" -eq 0 ]
	[[ "$output" == *"memory=12GB"* ]]
	[[ "$output" == *"processors=8"* ]]
	[[ "$output" == *"swap=8GB"* ]]
	[[ "$output" == *"autoMemoryReclaim=gradual"* ]]
	[[ "$output" == *"sparseVhd=true"* ]]
	[[ "$output" != *"memory=4GB"* ]]
}

@test "wslconfig: swapFile is omitted when D:\\WSL does not exist" {
	if [ -e "D:/WSL" ]; then
		skip "D:/WSL resolves on this host"
	fi
	run render_for_host "WSWPRIV01"
	[ "$status" -eq 0 ]
	[[ "$output" == *"swap=8GB"* ]]
	[[ "$output" != *"swapFile="* ]]
}
