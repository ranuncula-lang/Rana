#!/bin/sh
# Lay out the browser build in the form of the OCaml rana's release (browser/build.sh there), so that the
# playground fetches it unchanged: four files in one folder (default dist/browser).
#   rana.js         ES module; its default export keeps the contract with the playground (web/rana.js)
#   rana_web.js     the Scala.js output (main.js) with its loader (__loader.js) put in, read by rana.js
#   code-<h>.wasm   the body of Rana; <h> is the first 20 hex digits of its SHA-256
#   regex.wasm      the standard regex extension (stdext/regex.wasm; the build also has it built in)
# and LICENSE and THIRD-PARTY-NOTICES.txt (the playground takes the four files above and leaves these).
# Run `sbt ranaJS/fullLinkJS` first.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$root/dist/browser}
opt="$root/rana/js/target/scala-3.10.1/rana-opt"
for f in main.js main.wasm __loader.js; do
  [ -f "$opt/$f" ] || { echo "dist-browser.sh: $opt/$f is missing (run sbt ranaJS/fullLinkJS)" >&2; exit 1; }
done
h=$(sha256sum "$opt/main.wasm" | cut -c1-20)
rm -rf "$out"
mkdir -p "$out"
cp "$opt/main.wasm" "$out/code-$h.wasm"

# Stop when the generated code changes shape: each pattern must occur exactly once.
check() {
  n=$(grep -c -F "$2" "$1" || true)
  if [ "$n" != 1 ]; then echo "dist-browser.sh: $1 has $n lines with \"$2\" (expected 1)" >&2; exit 1; fi
}
check "$opt/__loader.js" 'export async function load('
check "$opt/main.js" 'import { load as __load } from "./__loader.js";'
check "$opt/main.js" '(await __load("./main.wasm",'
check "$root/web/rana.js" 'from "./main.js";'
# Keep the literal `"./code-<h>.wasm"` in rana_web.js: the playground (scripts/fetch-rana.mjs) reads the name of
# the body from it.
{
  echo "// Rana, browser build: the Scala.js output with its loader. Read by rana.js; code-$h.wasm is beside it."
  sed 's/^export async function load(/async function __load(/' "$opt/__loader.js"
  sed -e '/^import { load as __load } from "\.\/__loader\.js";$/d' \
      -e "s|(await __load(\"./main.wasm\",|(await __load(\"./code-$h.wasm\",|" "$opt/main.js"
} > "$out/rana_web.js"
sed 's|from "./main.js";|from "./rana_web.js";|; s|Put main.js, main.wasm and __loader.js (the Scala.js output)|Put rana_web.js and code-*.wasm|' \
  "$root/web/rana.js" > "$out/rana.js"
cp "$root/stdext/regex.wasm" "$out/regex.wasm"
cp "$root/LICENSE" "$root/THIRD-PARTY-NOTICES.txt" "$out/"
chmod 644 "$out"/*
ls -l "$out"
