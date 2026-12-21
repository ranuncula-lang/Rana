#!/bin/bash
# Run tests/programs/*.rana on the JVM build and the browser build (Node.js); compare stdout and the exit code
# with the expected files (made with the OCaml rana 0.10.0).
set -u
cd "$(dirname "$0")/.."
# RANA_JVM: the launcher to test (default tools/rana-jvm); RANA_TARGETS: "jvm", "node" or both (default)
JVM="${RANA_JVM:-tools/rana-jvm}"
fail=0
for f in tests/programs/*.rana; do
  b="${f%.rana}"
  for target in ${RANA_TARGETS:-jvm node}; do
    if [ $target = jvm ]; then out=$($JVM run "$f" 2>/tmp/rana-test-err); code=$?
    else out=$(node tools/rana-node.mjs "$f" 2>/tmp/rana-test-err); code=$?; fi
    if [ "$out" == "$(cat "$b.out")" ] && [ "$code" == "$(cat "$b.exit")" ]; then echo "ok   $target $(basename "$f")"
    else echo "FAIL $target $(basename "$f") (exit $code)"; cat /tmp/rana-test-err; fail=1; fi
  done
done
exit $fail
