#!/bin/bash
# WASI 0.1 for extensions: run tests/wasi/*.rncl (the extension tests/wasi/ext, built to
# tests/wasi/wasm_modules/wasi_check.wasm) and compare standard output, standard error and the exit code with
# tests/wasi/expected, which was recorded with the OCaml rana 0.11.0 (wasmtime).
#   tools/test-wasi.sh                         check tools/rana-jvm (or $RANA_JVM)
#   RANA_OCAML=path/to/rana tools/test-wasi.sh record the expected files again with the OCaml rana
# Each program runs in a fresh copy of tests/wasi (the preopened "."), with the arguments `a1` and `a 2`, the
# variable RANA_WASI_TEST=v1, tests/wasi/input.txt as standard input, and `wasi_link_out`, a link to a folder
# outside the copy. The programs listed in tests/wasi/expected/DIFFERENCES keep their expected files (Rana-Scala
# differs there on purpose; tests/wasi/README.md).
set -u
cd "$(dirname "$0")/.."
here=$(pwd)
JVM="${RANA_JVM:-$here/tools/rana-jvm}"
exp="$here/tests/wasi/expected"
mkdir -p "$exp"
fail=0
for f in tests/wasi/*.rncl; do
  name=$(basename "$f" .rncl)
  tmp=$(mktemp -d)
  mkdir "$tmp/work" "$tmp/outside"
  echo x > "$tmp/outside/x.txt"
  cp -r tests/wasi/*.rncl tests/wasi/input.txt tests/wasi/wasm_modules "$tmp/work/"
  ln -s "$tmp/outside" "$tmp/work/wasi_link_out"
  if [ -n "${RANA_OCAML:-}" ] && grep -qx "$name" "$exp/DIFFERENCES"; then
    echo "kept $name (see tests/wasi/README.md)"
  elif [ -n "${RANA_OCAML:-}" ]; then
    (cd "$tmp/work" && RANA_WASI_TEST=v1 "$RANA_OCAML" run "$name.rncl" a1 "a 2" < input.txt > "$exp/$name.out" 2> "$exp/$name.err"; echo $? > "$exp/$name.exit")
    ls "$tmp/outside" > "$exp/$name.outside"
    echo "recorded $name"
  else
    (cd "$tmp/work" && RANA_WASI_TEST=v1 "$JVM" run "$name.rncl" a1 "a 2" < input.txt > "$tmp/out" 2> "$tmp/err"; echo $? > "$tmp/exit")
    ls "$tmp/outside" > "$tmp/outside.ls"
    if cmp -s "$tmp/out" "$exp/$name.out" && cmp -s "$tmp/err" "$exp/$name.err" && cmp -s "$tmp/exit" "$exp/$name.exit" \
       && cmp -s "$tmp/outside.ls" "$exp/$name.outside"; then
      echo "ok   $name"
    else
      echo "FAIL $name"
      diff "$exp/$name.out" "$tmp/out"; diff "$exp/$name.err" "$tmp/err"; diff "$exp/$name.exit" "$tmp/exit"
      diff "$exp/$name.outside" "$tmp/outside.ls"
      fail=1
    fi
  fi
  rm -rf "$tmp"
done
[ -n "${RANA_OCAML:-}" ] || { [ $fail = 0 ] && echo "wasi: all passed"; }
exit $fail
