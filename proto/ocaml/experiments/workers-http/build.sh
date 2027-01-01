#!/bin/sh
# Builds dist/workers-http, a Worker whose Rana handler (app.rana) calls Http.send. test.sh runs it with `wrangler dev`.
set -e
cd "$(dirname "$0")/../.."
here=experiments/workers-http
out=dist/workers-http
RANA_VENDOR=yes dune build $here/main.bc
rm -rf $out && mkdir -p $out
wasm_of_ocaml --opt 2 --effects disabled $here/wait.wat $here/wait.js _build/default/$here/main.bc -o $out/rana.js
mv $out/rana.assets/*.wasm $out/rana.wasm && rmdir $out/rana.assets
cp $here/host.mjs $here/worker.mjs $here/wrangler.toml $out/
cp $here/app.rana $out/app.rana.txt
ls -l $out
