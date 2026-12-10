#!/usr/bin/env bash
# Check that the packaged lints run: lint a crate that breaks `debug_remnants`
# and require the warning. Run inside a Nix dev shell from mkDevShell, which sets
# RUST_LINTS_LIB and DYLINT_DRIVER_PATH to the packaged library and driver.
set -euo pipefail

crate="$(mktemp -d)"
trap 'rm -rf "$crate"' EXIT

mkdir "$crate/src"
cat >"$crate/Cargo.toml" <<'TOML'
[package]
name = "packaged-lints-check"
version = "0.0.0"
edition = "2024"
TOML
cat >"$crate/src/lib.rs" <<'RUST'
pub fn greet() {
    println!("hello");
}
RUST

cd "$crate"
output="$(cargo dylint --lib-path "$RUST_LINTS_LIB" 2>&1)" || {
  echo "$output"
  echo "ERROR: cargo dylint failed" >&2
  exit 1
}
echo "$output"
if ! grep -q 'debug_remnants' <<<"$output"; then
  echo "ERROR: the packaged lints did not report debug_remnants" >&2
  exit 1
fi
