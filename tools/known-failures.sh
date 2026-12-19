#!/bin/sh
# Check a test log against tests/known-failures.txt.
# Usage: tools/known-failures.sh SUITE LOG
# The log passes when the failures it counts (the sum of M - N over its "N/M passed" lines) are exactly the
# known failures of SUITE that it reports, as a line "FAIL <name>" or "FAIL <name> ...".
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
suite=$1 log=$2
failed=$(sed -n 's|^\([0-9][0-9]*\)/\([0-9][0-9]*\) passed.*|\1 \2|p; s|^[a-z ]*: \([0-9][0-9]*\)/\([0-9][0-9]*\) passed.*|\1 \2|p' "$log" |
  awk '{ f += $2 - $1 } END { print f + 0 }')
matched=0
tab=$(printf '\t')
while IFS='|' read -r s name reason; do
  s=$(echo "$s" | sed 's/^ *//; s/ *$//'); name=$(echo "$name" | sed 's/^ *//; s/ *$//')
  case $s in ""|\#*) continue ;; esac
  [ "$s" = "$suite" ] || continue
  if grep -q -F -x "FAIL $name" "$log" || grep -q -F "FAIL $name " "$log"; then
    echo "known failure: $name ($(echo "$reason" | sed 's/^ *//'))"
    matched=$((matched + 1))
  fi
done < "$root/tests/known-failures.txt"
if [ "$failed" != "$matched" ]; then
  echo "$suite: $failed failures, $matched of them known" >&2
  exit 1
fi
