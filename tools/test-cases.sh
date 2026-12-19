#!/bin/sh
# Run the cases of the OCaml rana (the ranuncula submodule) with rana.CaseRunner on the JVM.
# Usage: tools/test-cases.sh [PREFIX]
# The exit code is 0 when every failing case is listed in tests/known-failures.txt.
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
[ -d "$root/ranuncula/tests/cases" ] || git -C "$root" submodule update --init ranuncula
# from ranuncula/tests, as the OCaml test runner (cases name files as cases/...), with the same fixtures
# (tests/run_tests.ml): an environment variable that is not valid UTF-8 and a link loop for io.glob (the other
# fixtures are in the repository)
cd "$root/ranuncula/tests"
export RANA_TEST_BAD_UTF8="$(printf 'a\377b')"
rm -f cases/glob_fixture/loop && ln -s . cases/glob_fixture/loop
export LC_ALL=C.UTF-8
log=$(mktemp)
status=0
java -Xss64m -cp "$(cat "$root/rana/jvm/target/classpath.txt")" rana.CaseRunner cases "$@" | tee "$log"
rm -f cases/glob_fixture/loop
known="$root/tests/known-failures.txt"
for f in $(sed -n 's/^FAIL \([^ ]*\).*/\1/p' "$log"); do
  if grep -q "^$f " "$known"; then echo "known failure: $f"; else status=1; fi
done
grep -q "passed$" "$log" || status=1
rm -f "$log"
exit $status
