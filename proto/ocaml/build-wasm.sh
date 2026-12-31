#!/bin/sh
# Builds the WASM versions into dist/ (needs wasm_of_ocaml-compiler and Binaryen):
#   dist/rana-wasi.js, dist/rana-wasi.assets/code.wasm   WASI preview 1; code.wasm runs by itself in wasmtime
#   dist/rana-node.js, dist/rana-node.assets/*.wasm      Node.js through the JavaScript runtime of wasm_of_ocaml
set -e
cd "$(dirname "$0")"
dune build bin/wasm.bc
mkdir -p dist
wasm_of_ocaml --opt 2 --effects disabled --enable wasi _build/default/bin/wasm.bc -o dist/rana-wasi.js
wasm_of_ocaml --opt 2 --effects disabled _build/default/bin/wasm.bc -o dist/rana-node.js
ls -l dist/*.assets/*.wasm
