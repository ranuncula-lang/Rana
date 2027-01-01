#!/bin/sh
# The Worker of build.sh in `wrangler dev` (on this machine, nothing is deployed), against tests/http/server.mjs: one
# request of each kind, then eight at once. usage: test.sh [COMMAND of wrangler]
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$here/../../../..
wrangler=${1:-npx wrangler@4}
work=$(mktemp -d)
pids=""
trap 'kill $pids 2>/dev/null; rm -rf "$work"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 -days 1 -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
node "$root/tests/http/server.mjs" 18788 "$work/key.pem" "$work/cert.pem" & pids="$pids $!"
cd "$here/../../dist/workers-http" || exit 1
WRANGLER_SEND_METRICS=false $wrangler dev --port 18787 --ip 127.0.0.1 > "$work/log" 2>&1 < /dev/null & pids="$pids $!"
base=http://127.0.0.1:18787
i=0; until curl -s -m 5 -o "$work/has" $base/x/has; do i=$((i + 1)); [ $i -gt 200 ] && { cat "$work/log"; exit 1; }; sleep 0.2; done
echo "JSPI is there: $(cat "$work/has")"
for way in jspi resume; do
  for p in one three caught refused fail; do
    echo "$way /$p -> $(curl -s -m 20 -w ' %{http_code} %{time_total} s' "$base/$way/$p" | tr '\n' '|')"
  done
  t=$(date +%s%3N); jobs=""
  for n in 1 2 3 4 5 6 7 8; do curl -s -m 20 "$base/$way/slow" > "$work/$n" & jobs="$jobs $!"; done
  wait $jobs
  echo "$way: eight requests that wait 500 ms, at once: $(cat "$work"/[1-8] | sort | uniq -c | tr -s ' \n' ' ') in $(($(date +%s%3N) - t)) ms"
done
grep -i "error\|fail" "$work/log" | head -5
