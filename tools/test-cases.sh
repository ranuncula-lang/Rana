#!/bin/sh
# Run the cases of the OCaml rana (the ranuncula submodule) with rana.CaseRunner on the JVM.
# Usage: tools/test-cases.sh [PREFIX]
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
[ -d "$root/ranuncula/tests/cases" ] || git -C "$root" submodule update --init ranuncula
exec java -Xss64m -cp "$(cat "$root/rana/jvm/target/classpath.txt")" rana.CaseRunner "$root/ranuncula/tests/cases" "$@"
