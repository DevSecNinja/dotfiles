#!/usr/bin/env bats

# Test ~/.ssh/config rendering for the Orca agent server (svlazorca).
# AI agents run there, so none of its entries may forward the SSH agent.

setup() {
	REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
	export REPO_ROOT
	export PATH="${HOME}/.local/bin:${PATH}"

	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed"
	fi
	if ! command -v ssh >/dev/null 2>&1; then
		skip "OpenSSH client not installed"
	fi

	SSH_CONFIG="$(mktemp)"
	export SSH_CONFIG
	chezmoi execute-template \
		--source "$REPO_ROOT/home" \
		--override-data '{"privateDomain":"example.test","isWork":false,"useYubiKey":false,"username":"admin"}' \
		--file "$REPO_ROOT/home/private_dot_ssh/config.tmpl" >"$SSH_CONFIG"
}

teardown() {
	rm -f "$SSH_CONFIG"
}

resolve() {
	ssh -G -F "$SSH_CONFIG" "$1"
}

@test "ssh-config: svlazorca entries never forward the SSH agent" {
	for host in svlazorca.example.test svlazorca-orca svlazorca-orca-tunnel; do
		run resolve "$host"
		[ "$status" -eq 0 ]
		[[ "$output" == *"hostname svlazorca.example.test"* ]]
		[[ "$output" == *"forwardagent no"* ]]
	done
}

@test "ssh-config: svlazorca-orca logs in as orca without a port forward" {
	run resolve svlazorca-orca
	[ "$status" -eq 0 ]
	[[ "$output" == *"user orca"* ]]
	[[ "$output" != *"localforward"* ]]
}

@test "ssh-config: svlazorca-orca-tunnel forwards the Orca app port" {
	run resolve svlazorca-orca-tunnel
	[ "$status" -eq 0 ]
	[[ "$output" == *"user orca"* ]]
	[[ "$output" == *"localforward 6768 [127.0.0.1]:6768"* ]]
	[[ "$output" == *"exitonforwardfailure yes"* ]]
}

@test "ssh-config: admin entry for svlazorca keeps the default user" {
	run resolve svlazorca.example.test
	[ "$status" -eq 0 ]
	[[ "$output" == *"user admin"* ]]
}
