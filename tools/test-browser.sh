#!/bin/sh
# Run the browser tests of the OCaml rana 0.11.1 (browser/test) on Node.js against the browser build of this rana:
# the three files of a release, laid out by tools/dist-browser.sh (web/rana.js, the contract of the OCaml rana.js,
# with the Scala.js output). Build first: sbt ranaJS/fullLinkJS.
#   1. tests/cases through run, check and test (run_tests.mjs, with the browser expectations of browser_cases.mjs)
#   2. large inputs, tokenize, exit codes and the diagnostics contract
#   3. the appendix sample (examples/sample) prints 245
# The OCaml-only parts of browser/test.sh (random_test and grapheme_test compiled to wasm) are not run; the same
# checks are tools/grapheme-node.mjs here.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
dist="$root/target/browser-dist"
"$root/tools/dist-browser.sh" "$dist" > /dev/null || exit 1
cd "$root"
status=0
log="$root/target/browser-test.log"
: > "$log"
for t in "run_tests.mjs $dist tests/cases" "large.mjs $dist" "tokenize.mjs $dist" "exit_codes.mjs $dist" \
         "diagnostics.mjs $dist" "sample.mjs $dist examples/sample"; do
  echo "== ${t%% *}"
  node --stack-size=${RANA_NODE_STACK:-984} browser/test/$t > "$log.one" 2>&1; rc=$?
  cat "$log.one"; cat "$log.one" >> "$log"
  # a failing run must have printed its count (its failures are then checked below)
  if [ $rc != 0 ] && ! grep -q " passed" "$log.one"; then status=1; fi
done
rm -f "$log.one"
# the failures must be the ones listed for the suite "browser" in tests/known-failures.txt
"$root/tools/known-failures.sh" browser "$log" || status=1
exit $status
