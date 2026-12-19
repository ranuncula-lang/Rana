#!/bin/sh
# Run the cases with rana.CaseRunner on the JVM:
#   tests/cases        the cases of the OCaml rana 0.11.1 (ranuncula 6e701c9), with its expected results
#   tests/scala-cases  this implementation's own cases (only when no PREFIX is given)
# Usage: tools/test-cases.sh [PREFIX]
# The exit code is 0 when the failing cases are the ones listed in tests/known-failures.txt.
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
cp="$(cat "$root/rana/jvm/target/classpath.txt")"
# from tests, as the OCaml test runner (cases name files as cases/...), with the fixtures that its run_tests.ml
# made: an environment variable and a file name that are not valid UTF-8, a link with a valid name to that
# file, and a link loop for io.glob. They are made here, not kept in the repository (macOS cannot check out a
# file name that is not valid UTF-8).
cd "$root/tests"
export RANA_TEST_BAD_UTF8="$(printf 'a\377b')"
mkdir -p bad_utf8_dir cases/glob_fixture/.hdir
: > "bad_utf8_dir/$(printf 'x\377.txt')"
rm -f bad_utf8_link cases/glob_fixture/loop
ln -s "bad_utf8_dir/$(printf 'x\377.txt')" bad_utf8_link
ln -s . cases/glob_fixture/loop
export LC_ALL=C.UTF-8
log=$(mktemp)
status=0
java -Xss64m -cp "$cp" rana.CaseRunner cases "$@" | tee "$log"
rm -rf cases/glob_fixture/loop bad_utf8_link bad_utf8_dir
grep -q " passed$" "$log" || status=1
if [ $# = 0 ]; then
  echo "== scala-cases"
  java -Xss64m -cp "$cp" rana.CaseRunner scala-cases | tee -a "$log"
  [ "$(grep -c " passed$" "$log")" = 2 ] || status=1
fi
"$root/tools/known-failures.sh" cases "$log" || status=1
rm -f "$log"
exit $status
