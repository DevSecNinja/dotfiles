#!/usr/bin/env bats
# Tests for Chezmoi apply dry-run validation
#
# chezmoi 2.75+ runs `init --apply` as a separate `chezmoi apply` process that
# reads the generated config from disk, and `init --dry-run` never writes that
# config. `init --apply --dry-run` therefore renders templates without the
# config template's data (e.g. `.installType`). Instead, run a real `init` that
# writes chezmoi's own config and state to a throwaway directory, then a
# dry-run `apply`.

# Setup function runs before each test
setup() {
	# Get repository root
	REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
	export REPO_ROOT

	# Ensure PATH includes ~/.local/bin for chezmoi
	export PATH="${HOME}/.local/bin:${PATH}"

	TEMP_DIR="$(mktemp -d)"
}

teardown() {
	rm -rf "$TEMP_DIR"
}

# Keep the generated config, persistent state and cache out of the real
# ~/.config/chezmoi. HOME is left alone so mise shims keep working.
isolated_chezmoi() {
	chezmoi \
		--config="$TEMP_DIR/chezmoi.yaml" \
		--persistent-state="$TEMP_DIR/chezmoistate.boltdb" \
		--cache="$TEMP_DIR/cache" \
		"$@"
}

@test "test-chezmoi-apply: chezmoi command is available" {
	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed (requires manual installation for test)"
	fi

	run chezmoi --version
	[ "$status" -eq 0 ]
}

@test "test-chezmoi-apply: init and dry-run apply succeed" {
	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed"
	fi

	cd "$REPO_ROOT/home"
	run isolated_chezmoi init --no-tty --source=.
	[ "$status" -eq 0 ]

	run isolated_chezmoi apply --dry-run --no-tty --source=.
	echo "$output"
	[ "$status" -eq 0 ]
}

@test "test-chezmoi-apply: dry-run does not create managed files" {
	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed"
	fi

	# Use a separate destination directory so we can verify that the dry-run
	# apply doesn't write any managed files to it.
	local temp_dest="$TEMP_DIR/dest"
	mkdir -p "$temp_dest"

	cd "$REPO_ROOT/home"
	run isolated_chezmoi init --no-tty --source=.
	[ "$status" -eq 0 ]

	run isolated_chezmoi apply --dry-run --no-tty --source=. --destination="$temp_dest"
	echo "$output"
	[ "$status" -eq 0 ]

	# In dry-run mode, no files should be created in the destination
	local file_count
	file_count=$(find "$temp_dest" -type f 2>/dev/null | wc -l)
	[ "$file_count" -eq 0 ]
}

@test "test-chezmoi-apply: can read source directory" {
	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed"
	fi

	cd "$REPO_ROOT/home"
	run chezmoi source-path --source=.
	[ "$status" -eq 0 ]
}

@test "test-chezmoi-apply: managed files list is not empty" {
	if ! command -v chezmoi >/dev/null 2>&1; then
		skip "Chezmoi not installed"
	fi

	cd "$REPO_ROOT/home"
	run isolated_chezmoi init --no-tty --source=.
	[ "$status" -eq 0 ]

	run isolated_chezmoi managed --source=.
	[ "$status" -eq 0 ]
	[ -n "$output" ]
}
