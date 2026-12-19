#!/bin/sh
# Run the port of the OCaml rana's tests/fmt_test.ml (rana.FmtTest) from ranuncula/tests: the expected results of
# tests/fmt, and an unchanged syntax tree and idempotence over the cases, the examples, the prelude and the code
# examples of docs/reference.typ.
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/ranuncula/tests"
exec java -Xss64m -cp "$(cat "$root/rana/jvm/target/classpath.txt")" rana.FmtTest
