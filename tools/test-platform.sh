#!/bin/bash
# Platform behaviour of the JVM build that the case tests cannot set up: Io.glob and Io.list-dir with names that
# are not valid UTF-8, and the locale the launcher sets. The expected output is in tests/platform/*.out (the glob
# part as given by the OCaml rana 0.11.0). RANA_JVM: the launcher to test (default tools/rana-jvm).
set -u
cd "$(dirname "$0")/.."
here=$(pwd)
JVM="${RANA_JVM:-$here/tools/rana-jvm}"
fail=0
tmp=$(mktemp -d)
cp tests/platform/*.rncl "$tmp/"
cd "$tmp"
mkdir -p d/sub
touch d/ok.txt "d/café.txt" "$(printf 'd/x\377.txt')" d/sub/a.txt "$(printf 'd/sub/b\376')"
mkdir "$(printf 'd/bad\377dir')"; touch "$(printf 'd/bad\377dir/in.txt')"
check() { # name, expected file, command...
  local name=$1 exp=$2; shift 2
  if "$@" > out.txt 2>&1 && cmp -s out.txt "$exp"; then echo "ok   $name"
  else echo "FAIL $name"; diff "$exp" out.txt; fail=1; fi
}
check "glob with invalid UTF-8 names" "$here/tests/platform/glob-invalid-utf8.out" "$JVM" run glob-invalid-utf8.rncl
check "locale: LC_ALL=C" "$here/tests/platform/locale-C.out" env LC_ALL=C "$JVM" run locale.rncl
check "locale: LC_ALL unset, LANG unset" "$here/tests/platform/locale-unset.out" env -u LC_ALL -u LANG -u LC_CTYPE "$JVM" run locale.rncl
check "locale: LC_ALL empty" "$here/tests/platform/locale-empty.out" env -u LANG -u LC_CTYPE LC_ALL= "$JVM" run locale.rncl
check "locale: UTF-8 (left as it is)" "$here/tests/platform/locale-utf8.out" env LC_ALL=C.UTF-8 "$JVM" run locale.rncl
cd "$here"; rm -rf "$tmp"
[ $fail = 0 ] && echo "platform: all passed"
exit $fail
