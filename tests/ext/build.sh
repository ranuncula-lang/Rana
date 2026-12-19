#!/bin/sh
# Rebuild the test wasm modules (tests/cases/wasm_modules).
#   rustup target add wasm32-unknown-unknown wasm32-wasip1
set -e
cd "$(dirname "$0")"
T="$(cd ../.. && pwd)/_cargo"
(cd pure && cargo build --release --target wasm32-unknown-unknown --target-dir $T)
(cd init && cargo build --release --target wasm32-unknown-unknown --target-dir $T)
(cd envimport && cargo build --release --target wasm32-unknown-unknown --target-dir $T)
(cd noabi && cargo build --release --target wasm32-unknown-unknown --target-dir $T)
(cd abi1 && cargo build --release --target wasm32-unknown-unknown --target-dir $T)
(cd wasi && cargo build --release --target wasm32-wasip1 --target-dir $T)
cp $T/wasm32-unknown-unknown/release/ext_pure.wasm $T/wasm32-unknown-unknown/release/ext_envimport.wasm \
   $T/wasm32-unknown-unknown/release/ext_init.wasm \
   $T/wasm32-unknown-unknown/release/ext_noabi.wasm $T/wasm32-unknown-unknown/release/ext_abi1.wasm \
   $T/wasm32-wasip1/release/ext_wasi.wasm ../cases/wasm_modules/
