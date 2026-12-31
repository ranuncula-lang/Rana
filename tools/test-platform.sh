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
cp tests/platform/*.rana "$tmp/"
cd "$tmp"
mkdir -p d/sub
touch d/ok.txt "d/café.txt" "$(printf 'd/x\377.txt')" d/sub/a.txt "$(printf 'd/sub/b\376')"
mkdir "$(printf 'd/bad\377dir')"; touch "$(printf 'd/bad\377dir/in.txt')"
check() { # name, expected file, command...
  local name=$1 exp=$2; shift 2
  if "$@" > out.txt 2>&1 && cmp -s out.txt "$exp"; then echo "ok   $name"
  else echo "FAIL $name"; diff "$exp" out.txt; fail=1; fi
}
check "glob with invalid UTF-8 names" "$here/tests/platform/glob-invalid-utf8.out" "$JVM" run glob-invalid-utf8.rana
check "locale: LC_ALL=C" "$here/tests/platform/locale-C.out" env LC_ALL=C "$JVM" run locale.rana
check "locale: LC_ALL unset, LANG unset" "$here/tests/platform/locale-unset.out" env -u LC_ALL -u LANG -u LC_CTYPE "$JVM" run locale.rana
check "locale: LC_ALL empty" "$here/tests/platform/locale-empty.out" env -u LANG -u LC_CTYPE LC_ALL= "$JVM" run locale.rana
check "locale: UTF-8 (left as it is)" "$here/tests/platform/locale-utf8.out" env LC_ALL=C.UTF-8 "$JVM" run locale.rana

# #3: rana fmt on invalid UTF-8 gives E0104 and exit 2
printf 'main: "\xff",\n' > bad_utf8.rana
"$JVM" fmt bad_utf8.rana > /dev/null 2> fmt_err.txt; rc=$?
if [ $rc = 2 ] && grep -q E0104 fmt_err.txt; then echo "ok   rana fmt invalid UTF-8 (E0104, exit 2)"
else echo "FAIL rana fmt invalid UTF-8 (rc=$rc)"; cat fmt_err.txt; fail=1; fi

# Q3: rana doc escapes control characters (S5)
printf ';;; hello \033[31mred\nmain: 1,\n' > doc_esc.rana
"$JVM" doc doc_esc.rana > doc_out.txt 2> doc_err.txt; rc=$?
if [ $rc = 0 ] && grep -qF '\u{1B}[31mred' doc_out.txt && ! grep -q $'\033' doc_out.txt; then
  echo "ok   rana doc escapes control characters (S5)"
else echo "FAIL rana doc S5 (rc=$rc)"; cat doc_out.txt; cat doc_err.txt; fail=1; fi

# Q1: --max-memory applies to Text and Bytes built-ins
for expr in \
  'Text.replace "a" (Text.repeat 10000 "b") (Text.repeat 3000 "a")' \
  'cat (Text.repeat 12000000 "a") (Text.repeat 12000000 "b")' \
  'Text.pad-start 25000000 "a" ""' \
  'cat (Bytes.of-text (Text.repeat 12000000 "a")) (Bytes.of-text (Text.repeat 12000000 "b"))' \
  'Json.write (Json.Array (List.repeat 3000 (Json.String (Text.repeat 10000 "a"))))' \
  'Json.write (Json.Array (List.repeat 1000000 (Json.Number 1)))' \
  'Text.graphemes (Text.repeat 10000000 "a")'; do
  "$JVM" run --max-memory 20M -e "$expr" > /dev/null 2> mem_err.txt; rc=$?
  if [ $rc = 3 ] && grep -q R0001 mem_err.txt; then echo "ok   --max-memory R0001: ${expr%% *}"
  else echo "FAIL --max-memory: $expr (rc=$rc)"; cat mem_err.txt; fail=1; fi
done

# #20: stdout write failure exits 3; broken pipe is silent and exits 3
if [ -w /dev/full ]; then
  "$JVM" -e 'Io.println "x"' > /dev/full 2> full_err.txt; rc=$?
  if [ $rc = 3 ] && grep -q R0017 full_err.txt; then echo "ok   stdout to /dev/full exits 3 (R0017)"
  else echo "FAIL stdout to /dev/full (rc=$rc)"; cat full_err.txt; fail=1; fi
fi
cat <<'EOF' > inf_out.rana
project { entry: Main.main, },
go: Num -> Eff {Io} Unit,
go: \n. do { Io.println "line \(n) padding 0123456789012345678901234567890123456789", go (+ n 1), },
main: go 0,
EOF
("$JVM" run inf_out.rana 2> pipe_err.txt; echo $? > pipe_rc.txt) | head -1 > /dev/null
prc=$(cat pipe_rc.txt)
if [ "$prc" = 3 ] && [ ! -s pipe_err.txt ]; then echo "ok   broken pipe exits 3 silently"
else echo "FAIL broken pipe (rc=$prc)"; cat pipe_err.txt; fail=1; fi

# 0.16.2 (adversarial, 4): through a pipe a line printed before a long computation arrives before the computation ends
cat <<'EOF' > slow_out.rana
project { entry: Main.main, },
fib: \n. case < n 2
  | True -> n
  | False -> + (fib (- n 1)) (fib (- n 2)),
main: do {
  Io.println "first",
  Io.println (display (fib 30)),
},
EOF
now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
"$JVM" run slow_out.rana | { IFS= read -r l; now_ms > first_at.txt; echo "$l" > first_line.txt; cat > /dev/null; now_ms > end_at.txt; }
gap=$(( $(cat end_at.txt) - $(cat first_at.txt) ))
if [ "$(cat first_line.txt)" = first ] && [ "$gap" -gt 200 ]; then echo "ok   a line comes through a pipe at once (${gap} ms before the end)"
else echo "FAIL a line through a pipe came ${gap} ms before the end ($(cat first_line.txt))"; fail=1; fi

cd "$here"; rm -rf "$tmp"
[ $fail = 0 ] && echo "platform: all passed"
exit $fail
