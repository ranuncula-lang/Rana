#!/bin/sh
# Tests the files for pages (tools/dist-browser.sh) in Node.js with the tests of browser/test, then in a Worker of
# Chromium, as the playground uses them.
# usage: test-browser.sh DIST   (Chromium: Node.js has to find Playwright)
set -u
root=$(cd "$(dirname "$0")/../.." && pwd)
dist=$(cd "$1" && pwd) || exit 2
cd "$root"
RANA_VERSION=$(sed -n 's/^pub const VERSION: &str = "\(.*\)";$/\1/p' rust/src/project.rs)
export RANA_VERSION
status=0
for t in "run_tests.mjs $dist tests/cases" "large.mjs $dist" "tokenize.mjs $dist" "exit_codes.mjs $dist" \
         "diagnostics.mjs $dist" "sample.mjs $dist examples/sample"; do
  node browser/test/$t > "$dist.log" 2>&1 || status=1
  grep -v "^ok \|^skip " "$dist.log"
done
rm -f "$dist.log"
node rust/tools/test-worker.cjs "$dist" || status=1
exit $status
