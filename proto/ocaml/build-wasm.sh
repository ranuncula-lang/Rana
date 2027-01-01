#!/bin/sh
# Builds the WASM versions into dist/ (needs wasm_of_ocaml-compiler, js_of_ocaml, Binaryen and Menhir):
#   dist/rana-wasi.js, dist/rana-wasi.assets/code.wasm   WASI preview 1; code.wasm runs by itself in wasmtime.
#                                                `extern` runs on an interpreter that is part of it
#   dist/rana-node.js, dist/rana-node.assets/*.wasm      Node.js through the JavaScript runtime of wasm_of_ocaml.
#                                                `extern` runs on the WebAssembly of Node.js
#   dist/lib/workers/                            what `rana bundle` puts in a Cloudflare Worker beside the program
set -e
cd "$(dirname "$0")"
./experiments/fetch.sh spec
RANA_VENDOR=yes dune build experiments/extern/js/main.bc wasi/main.bc workers/main.bc
mkdir -p dist
wasm_of_ocaml --opt 2 --effects disabled --enable wasi _build/default/wasi/main.bc -o dist/rana-wasi.js
wasm_of_ocaml --opt 2 --effects disabled _build/default/experiments/extern/js/main.bc -o dist/rana-node.js
workers=dist/lib/workers
rm -rf $workers && mkdir -p $workers
wasm_of_ocaml --opt 2 --effects disabled _build/default/workers/main.bc -o $workers/rana_worker.js
mv $workers/rana_worker.assets/*.wasm $workers/rana.wasm && rmdir $workers/rana_worker.assets
cp workers/host.mjs $workers/
# `rana bundle` takes these files only if they come from the same sources as itself
sed -n 's/^let text = "\(.*\)\\n"$/\1/p' _build/default/src/bundle_id.ml > $workers/version
ls -l dist/*.assets/*.wasm $workers
