# Rust toolchain (rustup), only when installed
# rustup's env.fish skips PATH entries that already exist, so this is safe
# alongside the rustup.fish snippet the rustup installer drops in conf.d.
if test -f "$HOME/.cargo/env.fish"
    source "$HOME/.cargo/env.fish"
end
