#!/bin/bash
# The cases of tests/scala-cases whose expected result is output (`;; out:` lines) on the browser build under
# Node.js (tools/rana-node.mjs), so that the JVM and the browser give the same output, and Io.utc-offset. Build first:
# sbt ranaJS/fullLinkJS.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
status=0
n=0
for f in "$root"/tests/scala-cases/*.rana; do
  grep -q '^;; out: ' "$f" || continue
  grep -q '^;; mode: \|^;; stdin\|^;; args: ' "$f" && continue
  # standard error and exit codes are CaseRunner's form ([stderr], [exit N]); browser/test/exit_codes.mjs checks them
  grep -q '^;; out: \[stderr\]\|^;; out: \[exit ' "$f" && continue
  n=$((n + 1))
  want=$(grep '^;; out: ' "$f" | sed 's/^;; out: //')
  got=$(cd "$root/tests/scala-cases" && node "$root/tools/rana-node.mjs" "$(basename "$f")" 2>&1)
  if [ "$want" = "$got" ]; then echo "ok   $(basename "$f")"
  else echo "FAIL $(basename "$f")"; diff <(echo "$want") <(echo "$got") 2>/dev/null | head -10; status=1; fi
done
# A77-8: Io.utc-offset is the offset of the host (Node.js follows TZ), as the JVM's (tools/test-serve.sh)
for tz in "UTC 0" "Asia/Tokyo 540" "Asia/Kolkata 330" "America/St_Johns -210"; do
  got=$(TZ=${tz% *} node "$root/tools/rana-node.mjs" "$root/tests/time/offset.rana" 2>&1)
  want=${tz#* }
  # St. John's keeps daylight saving time from March to November
  [ "${tz% *}" = America/St_Johns ] && [ "$(TZ=America/St_Johns date +%z)" = "-0230" ] && want=-150
  if [ "$got" = "$want" ]; then echo "ok   Io.utc-offset in ${tz% *}: $got"
  else echo "FAIL Io.utc-offset in ${tz% *}: $got (expected $want)"; status=1; fi
done
[ $status = 0 ] && echo "node cases: $n passed" || echo "node cases: FAIL"
exit $status
