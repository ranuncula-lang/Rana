#!/bin/sh
# Builds dist/rana, the native version with wasmi for `extern` (needs Cargo and a C compiler).
set -e
cd "$(dirname "$0")"
if [ ! -f vendor/wasmi/libwasmi_static.a ]; then
  (cd experiments/wasmi && cargo build --release)
  mkdir -p vendor/wasmi
  cp -R "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/wasmi_c_api_impl-2.0.6/include vendor/wasmi/
  cp experiments/wasmi/target/release/libwasmi_static.a vendor/wasmi/
fi
RANA_VENDOR=yes RANA_ROOT=$PWD dune build ./experiments/extern/capi/main.exe
mkdir -p dist
install -m 755 _build/default/experiments/extern/capi/main.exe dist/rana
ls -l dist/rana
