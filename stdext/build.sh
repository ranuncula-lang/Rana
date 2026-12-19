#!/bin/sh
# Rebuild stdext/regex.wasm, Rana-Scala's version of the standard regex extension (the OCaml version's
# stdext/regex plus compiled patterns by number). Requires Rust and the wasm32-unknown-unknown target:
#   rustup target add wasm32-unknown-unknown
set -e
cd "$(dirname "$0")"
cargo build --release --target wasm32-unknown-unknown --manifest-path regex/Cargo.toml --target-dir ../target/cargo
cp ../target/cargo/wasm32-unknown-unknown/release/ranuncula_regex.wasm regex.wasm
