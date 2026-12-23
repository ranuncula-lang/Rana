#!/bin/sh
# Lays out the files for pages, with the names that the playground fetches:
#   rana.js          the ES module that a page loads
#   rana_web.js      loads the .wasm file, whose name is in it as "./code-<hash>.wasm"
#   code-<hash>.wasm <hash> is the first 20 hex digits of its SHA-256
# and the licenses.
# usage: dist-browser.sh OUT [WASM]   First run: cargo build --release -p rana-web --target wasm32-unknown-unknown
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] || { echo "usage: dist-browser.sh OUT [WASM]" >&2; exit 2; }
out=$1
wasm=${2:-$root/target/wasm32-unknown-unknown/release/rana_web.wasm}
[ -f "$wasm" ] || { echo "dist-browser.sh: $wasm is missing" >&2; exit 1; }
hash=$(sha256sum "$wasm" | cut -c1-20)
mkdir -p "$out"
rm -f "$out"/code-*.wasm
cp "$wasm" "$out/code-$hash.wasm"
sed "s/code-HASH/code-$hash/" "$root/web/rana_web.js" > "$out/rana_web.js"
cp "$root/web/rana.js" "$root/../LICENSE" "$out/"
python3 "$root/tools/notices.py" rana-web wasm32-unknown-unknown > "$out/THIRD-PARTY-NOTICES.txt"
chmod 644 "$out"/*
