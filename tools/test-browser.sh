#!/bin/sh
# Run the OCaml rana's browser tests (ranuncula/browser/test) on Node.js against the browser build of this rana:
# the four files of a release, laid out by tools/dist-browser.sh (web/rana.js, the contract of the OCaml rana.js,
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
cd "$root/ranuncula"
status=0
for t in "run_tests.mjs $dist tests/cases" "large.mjs $dist" "tokenize.mjs $dist" "exit_codes.mjs $dist" \
         "diagnostics.mjs $dist" "sample.mjs $dist examples/sample"; do
  echo "== ${t%% *}"
  node --stack-size=${RANA_NODE_STACK:-984} browser/test/$t || status=1
done
exit $status
