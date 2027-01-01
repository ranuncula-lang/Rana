#!/bin/sh
# Builds dist/rana, the native version with wasmi for `extern` and rustls for https (needs Cargo and a C compiler).
# On Linux it is linked statically with musl (native/musl.sh) and needs nothing of the system it runs on; that needs
# rustup too, for Rust's libraries for musl.
set -e
cd "$(dirname "$0")"
here=$PWD
host=$(rustc -vV | sed -n 's/^host: //p')
target=$host
case "$host" in *-linux-*)
  target=${host%%-*}-unknown-linux-musl
  made_of=$(cksum < native/musl.sh)
  if [ "$(cat vendor/musl/made-of 2>/dev/null)" != "$made_of" ]; then
    rm -rf vendor/musl
    native/musl.sh vendor/musl
    echo "$made_of" > vendor/musl/made-of
  fi
  export RANA_LINK=-static RANA_MUSL="-specs=$here/vendor/musl/lib/musl-gcc.specs" ;;
esac
made_of=$(cat rust/Cargo.toml rust/Cargo.lock rust/src/lib.rs build-native.sh | cksum)
if [ "$(cat vendor/rust/made-of 2>/dev/null)" != "$made_of" ]; then
  [ "$target" = "$host" ] || rustup target add "$target"
  (cd rust && env "CC_$(echo "$target" | tr - _)=$([ "$target" = "$host" ] && echo cc || echo "$here/vendor/musl/bin/musl-gcc")" \
    cargo build --release --locked --target "$target")
  rm -rf vendor/rust && mkdir -p vendor/rust
  crates="${CARGO_HOME:-$HOME/.cargo}/registry/src"
  cp "$crates"/*/wasmi_c_api_impl-2.0.6/include/wasm.h "$crates"/*/rustls-ffi-0.15.8/src/rustls.h \
    "rust/target/$target/release/librana_rust.a" vendor/rust/
  # gcc's library for unwinding may need glibc; Rust has one for musl
  unwind=$(rustc --print target-libdir --target "$target")/self-contained/libunwind.a
  if [ "$target" != "$host" ]; then
    (cd vendor/rust && mv librana_rust.a part.a && cp "$unwind" unwind.a &&
      printf 'create librana_rust.a\naddlib part.a\naddlib unwind.a\nsave\nend\n' | ar -M && rm part.a unwind.a)
  fi
  echo "$made_of" > vendor/rust/made-of
fi
RANA_VENDOR=yes RANA_ROOT=$here dune build ./native/main.exe
mkdir -p dist
install -m 755 _build/default/native/main.exe dist/rana
ls -l dist/rana
