#!/bin/sh
# JSONTestSuite (https://github.com/nst/JSONTestSuite, test_parsing): y_ files must be accepted (and give the same
# value after Json.write and Json.parse), n_ files rejected; i_ files may go either way and are only counted. The
# suite is fetched into target/JSONTestSuite (JSON_TEST_SUITE: a folder that has it already).
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
rana=${RANA_JVM:-$root/tools/rana-jvm}
dir=${JSON_TEST_SUITE:-$root/target/JSONTestSuite}
if [ ! -d "$dir/test_parsing" ]; then
  rm -rf "$dir"
  git clone -q --depth 1 https://github.com/nst/JSONTestSuite "$dir" || exit 1
fi
out=$(mktemp)
trap 'rm -f "$out"' EXIT
"$rana" run "$root/tests/json/suite.rncl" "$dir/test_parsing" > "$out" || { echo "json suite: the program failed"; exit 1; }
status=0
y_bad=$(grep '^y_' "$out" | grep -v ' accepted$')
n_bad=$(grep '^n_' "$out" | grep -v ' rejected')
[ -z "$y_bad" ] || { echo "FAIL y_ files not accepted (or not given back):"; echo "$y_bad"; status=1; }
[ -z "$n_bad" ] || { echo "FAIL n_ files accepted:"; echo "$n_bad"; status=1; }
echo "y_: $(grep -c '^y_' "$out") files, n_: $(grep -c '^n_' "$out") files, i_: $(grep -c '^i_.* accepted' "$out") accepted and $(grep -c '^i_.* rejected' "$out") rejected"
if [ -n "${JSON_SUITE_SHOW_I:-}" ]; then grep '^i_' "$out"; fi
[ $status = 0 ] && echo "json suite: all passed" || echo "json suite: FAIL"
exit $status
