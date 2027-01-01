#!/bin/sh
# Builds dist/rustls/https (everything static but the C library) and dist/rustls/https-static (everything), and runs
# them against local servers. Needs Cargo and OpenSSL. CRYPTO=ring takes ring for the cryptography, not AWS-LC.
set -e
cd "$(dirname "$0")/../.."
out=$PWD/dist/rustls
[ "$CRYPTO" != ring ] || ring="-ccopt -DRING"
rm -rf "$out" && mkdir -p "$out/build"
(cd experiments/rustls && cargo build --release --no-default-features --features "${CRYPTO:-aws-lc}")
header=$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/rustls-ffi-0.15.8/src/rustls.h)
cp experiments/tls/net.ml experiments/rustls/main.ml experiments/rustls/stubs.c "$header" \
  experiments/rustls/target/release/librana_rust.a "$out/build/"
cd "$out/build"
link() { ocamlfind ocamlopt $ring -package unix -linkpkg stubs.c net.ml main.ml librana_rust.a -cclib -lm -o "$@"; }
link ../https
link ../https-static -ccopt -static
cd .. && rm -rf build
strip https https-static
ls -l https https-static
cd ../..
experiments/tls/test.sh dist/rustls/https dist/rustls/https-static
