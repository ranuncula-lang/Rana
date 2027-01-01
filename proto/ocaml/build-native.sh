#!/bin/sh
# Builds dist/rana, the native version with wasmi for `extern` and rustls for https (needs Cargo and a C compiler).
# On Linux it is linked statically, the C library too, and needs nothing of the system it runs on.
set -e
cd "$(dirname "$0")"
made_of=$(cat rust/Cargo.toml rust/Cargo.lock rust/src/lib.rs | cksum)
if [ "$(cat vendor/rust/made-of 2>/dev/null)" != "$made_of" ]; then
  (cd rust && cargo build --release --locked)
  rm -rf vendor/rust && mkdir -p vendor/rust
  crates="${CARGO_HOME:-$HOME/.cargo}/registry/src"
  cp "$crates"/*/wasmi_c_api_impl-2.0.6/include/wasm.h "$crates"/*/rustls-ffi-0.15.8/src/rustls.h \
    rust/target/release/librana_rust.a vendor/rust/
  echo "$made_of" > vendor/rust/made-of
fi
case "$(uname)" in Linux) export RANA_LINK=-static ;; esac
RANA_VENDOR=yes RANA_ROOT=$PWD dune build ./native/main.exe
mkdir -p dist
install -m 755 _build/default/native/main.exe dist/rana
ls -l dist/rana
