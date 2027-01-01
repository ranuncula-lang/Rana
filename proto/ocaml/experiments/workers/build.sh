#!/bin/sh
# Builds dist/workers, a Worker that answers each request with the output of app.rana. To try it:
#   cd dist/workers && npx wrangler@4 dev
set -e
cd "$(dirname "$0")/../.."
here=experiments/workers
out=dist/workers
RANA_VENDOR=yes dune build $here/main.bc
rm -rf $out && mkdir -p $out
wasm_of_ocaml --opt 2 --effects disabled _build/default/$here/main.bc -o $out/rana.js
mv $out/rana.assets/*.wasm $out/rana.wasm && rmdir $out/rana.assets
cp $here/host.mjs $here/worker.mjs $here/wrangler.toml $out/
cp $here/app.rana $out/app.rana.txt
ls -l $out
