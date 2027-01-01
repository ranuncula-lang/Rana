#!/bin/sh
# dist/snapshot-wasi.assets/code.wasm: the WASI version with the checked prelude inside. WASMTIME names the host that
# runs the first stage, which writes the snapshot.
set -e
cd "$(dirname "$0")/../.."
to_wasm() { wasm_of_ocaml --opt 2 --effects disabled --enable wasi "$1" -o "dist/$2.js"; }
mkdir -p dist
dune build experiments/snapshot/gen.bc
to_wasm _build/default/experiments/snapshot/gen.bc snapshot-gen
"${WASMTIME:-wasmtime}" run dist/snapshot-gen.assets/code.wasm > experiments/snapshot/wasm/prelude_snapshot.ml
RANA_WASM_SNAPSHOT=yes dune build experiments/snapshot/wasm/main.bc
to_wasm _build/default/experiments/snapshot/wasm/main.bc snapshot-wasi
