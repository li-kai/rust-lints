# Put the pinned toolchain and the matching cargo-dylint first on PATH when
# entering the supported mkDevShell environment.
#
# Cargo searches its own bin directory for subcommands before PATH unless PATH
# already lists it, so keep it here, after the packaged cargo-dylint.

export PATH="@RUST_TOOLCHAIN_BIN@:@RUSTUP_SHIM_BIN@:@CARGO_DYLINT_BIN@:${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
echo "Rust toolchain: $(@RUSTC_BIN@ --version)"

# Dylint prefers the deprecated driver path over DYLINT_HOME, so a value left
# over from an older shell would point at drivers for another toolchain.
unset DYLINT_DRIVER_PATH
