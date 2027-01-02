#!/bin/sh
# Builds the WASM versions into dist/ (needs wasm_of_ocaml-compiler, js_of_ocaml, Binaryen and Menhir):
#   dist/rana-wasi.js, dist/rana-wasi.assets/code.wasm   WASI preview 1; code.wasm runs by itself in wasmtime.
#                                                `extern` runs on an interpreter that is part of it
#   dist/rana-node.js, dist/rana-node.assets/*.wasm      Node.js through the JavaScript runtime of wasm_of_ocaml.
#                                                `extern` runs on the WebAssembly of Node.js
#   dist/lib/workers/                            what `rana bundle` puts in a Cloudflare Worker beside the program
#   dist/browser/                                the browser version: rana.js, rana_web.js and code-<hash>.wasm, as in a
#                                                release of the Scala version
set -e
cd "$(dirname "$0")"
./experiments/fetch.sh spec
RANA_VENDOR=yes dune build experiments/extern/js/main.bc wasi/main.bc workers/main.bc browser/main.bc
mkdir -p dist
wasm_of_ocaml --opt 2 --effects disabled --enable wasi wasi/host.wat _build/default/wasi/main.bc -o dist/rana-wasi.js
# node:wasi follows links that it should not: see wasi/main.ml
sed -i '1s/^/globalThis.jsoo_env={...globalThis.jsoo_env,RANA_WASI_NO_FILES:"1"};/' dist/rana-wasi.js
wasm_of_ocaml --opt 2 --effects disabled _build/default/experiments/extern/js/main.bc -o dist/rana-node.js
workers=dist/lib/workers
rm -rf $workers && mkdir -p $workers
wasm_of_ocaml --opt 2 --effects disabled _build/default/workers/main.bc -o $workers/rana_worker.js
mv $workers/rana_worker.assets/*.wasm $workers/rana.wasm && rmdir $workers/rana_worker.assets
cp workers/host.mjs $workers/
# `rana bundle` takes these files only if they come from the same sources as itself
sed -n 's/^let text = "\(.*\)\\n"$/\1/p' _build/default/src/bundle_id.ml > $workers/version
browser=dist/browser
rm -rf $browser && mkdir -p $browser
wasm_of_ocaml --opt 2 --effects disabled _build/default/browser/main.bc -o $browser/web.js
# the playground reads the name of the code from "./code-<hash>.wasm" in rana_web.js
code=code-$(sha256sum $browser/web.assets/*.wasm | cut -c1-20).wasm
mv $browser/web.assets/*.wasm "$browser/$code" && rmdir $browser/web.assets
sed -e "s/CODE/$code/" -e "/LOADER/{r $browser/web.js
d}" browser/loader.mjs > $browser/rana_web.js
rm $browser/web.js
cp browser/rana.js $browser/
ls -l dist/*.assets/*.wasm $workers $browser
