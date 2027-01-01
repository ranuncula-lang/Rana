#!/bin/sh
# How often the WASI version makes closures, reads function references and calls through them, by function:
#   count.sh FILE.rana...      (BINARYEN is the folder of wasm-dis and wasm-as, NODE the node command)
# The counts include the start of the program (start.rana), where the checker still uses closures.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$here/../..
out=$root/dist/count
b=${BINARYEN:+$BINARYEN/}
mkdir -p "$out"
(cd "$root" && dune build bin/wasm.bc)
wasm_of_ocaml --opt 2 --effects disabled --enable wasi --pretty --debuginfo "$root/_build/default/bin/wasm.bc" -o "$out/p.js"
"${b}wasm-dis" -all "$out/p.assets/code.wasm" -o "$out/p.wat"
python3 "$here/count.py" "$out/p.wat" "$out/counted.wat" "$out/sites.json"
"${b}wasm-as" -all --disable-custom-descriptors --disable-compact-imports "$out/counted.wat" -o "$out/counted.wasm"
for f in "$@"; do
  echo "== $f"
  "${NODE:-node}" --no-warnings "$here/run.js" "$out/counted.wasm" "$out/sites.json" run "$f"
done
