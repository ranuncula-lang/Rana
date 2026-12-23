#!/bin/sh
# Unpacks an archive of dist-native.sh in containers of other distributions, with nothing else installed, and runs
# programs with it: one without glibc, and one with a glibc much older than that of the computer that built it.
# usage: test-container.sh ARCHIVE [IMAGE...]   (needs docker)
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
archive=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
shift
[ $# -gt 0 ] || set -- alpine:3 debian:10
status=0
for image; do
  docker run --rm -i -v "$archive:/rana.tar.gz:ro" -v "$root/tests:/tests:ro" "$image" sh -s "$image" <<'TEST' || status=1
set -eu
mkdir -p /opt/rana
tar -C /opt/rana -xzf /rana.tar.gz
PATH=/opt/rana/$(ls /opt/rana)/bin:$PATH
rana --version
passed=0
for f in /tests/programs/*.rana; do
  b=${f%.rana}
  code=0
  out=$(rana run "$f" 2> /tmp/err) || code=$?
  if [ "$out" = "$(cat "$b.out")" ] && [ "$code" = "$(cat "$b.exit")" ]; then
    passed=$((passed + 1))
  else
    echo "FAIL $f (exit code $code)"; cat /tmp/err; exit 1
  fi
done
# a module with WASI, the time zone, and the REPL without a home folder
cp -r /tests/wasi /tmp/wasi
cd /tmp/wasi
code=0; rana run exit7.rana > /dev/null || code=$?
[ "$code" = 7 ] || { echo "FAIL exit7.rana (exit code $code)"; exit 1; }
[ "$(TZ=JST-9 rana run /tests/time/offset.rana)" = 540 ] || { echo "FAIL offset.rana"; exit 1; }
unset HOME
echo '+ 1 2' | rana repl | grep -q 3 || { echo "FAIL repl"; exit 1; }
echo "$passed programs, WASI, the time zone and the REPL work in $1"
TEST
done
exit $status
