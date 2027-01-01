#!/bin/sh
# Builds the WASM versions into dist/ (needs wasm_of_ocaml-compiler, js_of_ocaml, Binaryen and Menhir):
#   dist/rana-wasi.js, dist/rana-wasi.assets/code.wasm   WASI preview 1; code.wasm runs by itself in wasmtime.
#                                                `extern` runs on an interpreter that is part of it
#   dist/rana-node.js, dist/rana-node.assets/*.wasm      Node.js through the JavaScript runtime of wasm_of_ocaml.
#                                                `extern` runs on the WebAssembly of Node.js
set -e
cd "$(dirname "$0")"
./experiments/fetch.sh spec
RANA_VENDOR=yes dune build experiments/extern/js/main.bc wasi/main.bc
mkdir -p dist
wasm_of_ocaml --opt 2 --effects disabled --enable wasi _build/default/wasi/main.bc -o dist/rana-wasi.js
wasm_of_ocaml --opt 2 --effects disabled _build/default/experiments/extern/js/main.bc -o dist/rana-node.js
ls -l dist/*.assets/*.wasm
