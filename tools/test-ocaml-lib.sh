#!/bin/sh
# Run the ports of the OCaml rana's tests that call its library directly, from ranuncula/tests:
#   fmt       tests/fmt_test.ml (rana.FmtTest): expected results, unchanged syntax trees, idempotence
#   large     tests/large_test.ml (rana.LibTests large): stack use does not grow with the input
#   tokenize  tests/tokenize_test.ml (rana.LibTests tokenize): highlighting against tokenize_cases.txt
# Usage: tools/test-ocaml-lib.sh [fmt|large|tokenize ...]   (default: all three)
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/ranuncula/tests"
cp="$(cat "$root/rana/jvm/target/classpath.txt")"
status=0
for t in ${@:-fmt large tokenize}; do
  echo "== $t"
  if [ "$t" = fmt ]; then java -Xss64m -cp "$cp" rana.FmtTest || status=1
  else java -Xss8m -XX:+UseSerialGC -cp "$cp" rana.LibTests "$t" || status=1; fi
done
exit $status
