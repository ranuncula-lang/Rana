#!/bin/sh
# rana bundle --target workers (A70) under wrangler dev: tests/serve/app.rana answers tests/serve/requests.sh as in
# tests/serve/workers.out (as rana serve, except what a Worker cannot do); a slow request does not hold up others;
# Fail, Io.exit and a bad status give 500 with the reason in the log; an extern module (tests/serve/ext.rana) is
# taken into the Worker; one that imports WASI is refused (E0814). Needs wrangler (WRANGLER, default
# `npx --yes wrangler@4`) and the Worker runtime (node tools/dist-workers.mjs). RANA_JVM: the launcher to test.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
rana=${RANA_JVM:-$root/tools/rana-jvm}
wrangler=${WRANGLER:-npx --yes wrangler@4}
port=18787
work=$(mktemp -d)
pids=""
trap 'kill $pids 2>/dev/null; pkill -f "workerd serve" 2>/dev/null; rm -rf "$work"' EXIT
export WRANGLER_SEND_METRICS=false WRANGLER_HIDE_BANNER=true
status=0
fail() { echo "FAIL $1"; status=1; }
now() { node -e "console.log(Date.now())"; }
wait_for() { i=0; until curl -s -o /dev/null "$1"; do i=$((i + 1)); [ $i -gt 600 ] && return 1; sleep 0.1; done; }
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 -days 1 -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
node "$root/tests/http/server.mjs" 18788 "$work/key.pem" "$work/cert.pem" & pids="$pids $!"
wait_for http://127.0.0.1:18788/data.txt || { echo "the test server did not start"; exit 1; }

dev() { # DIR: start wrangler dev there
  (cd "$1" && TZ=Asia/Tokyo exec $wrangler dev --port $port --ip 127.0.0.1 > "$work/log" 2>&1) & pids="$pids $!"
  wait_for http://127.0.0.1:$port/ || { echo "wrangler dev did not start"; cat "$work/log"; exit 1; }
}
stop() { kill $pids 2>/dev/null; pkill -f "workerd serve" 2>/dev/null; sleep 1
  node "$root/tests/http/server.mjs" 18788 "$work/key.pem" "$work/cert.pem" & pids="$!"; wait_for http://127.0.0.1:18788/data.txt; }

"$rana" bundle --target workers --out "$work/app" "$root/tests/serve/app.rana" || exit 1
dev "$work/app"
sh "$root/tests/serve/requests.sh" http://127.0.0.1:$port > "$work/answers"
diff -u "$root/tests/serve/workers.out" "$work/answers" && echo "ok   answers" || fail "answers"
curl -s -o "$work/slow" http://127.0.0.1:$port/slow & slow=$!
sleep 0.2
t0=$(now); curl -s -o /dev/null http://127.0.0.1:$port/; t1=$(now)
wait $slow
ms=$((t1 - t0))
[ $ms -lt 500 ] && [ "$(cat "$work/slow")" = "slow" ] && echo "ok   a slow request does not hold up others (${ms} ms)" || fail "concurrency (${ms} ms)"
curl -s -o /dev/null http://127.0.0.1:$port/proxy
sleep 0.5
for want in "fetched 21 characters" "GET /fail: failed: HttpStatus 404" "GET /exit: runtime error [R0012]: Io.exit 3 cannot end a request" \
            "GET /bad-status: runtime error [R0011]: the status of the response is 99"; do
  grep -qF "$want" "$work/log" && echo "ok   log: $want" || fail "the log lacks: $want"
done
stop

"$rana" bundle --target workers --out "$work/ext" "$root/tests/serve/ext.rana" || exit 1
[ -f "$work/ext/ext/0-ext_pure.wasm" ] && echo "ok   the extern module is in the Worker" || fail "ext/0-ext_pure.wasm"
dev "$work/ext"
got=$(curl -s http://127.0.0.1:$port/x)
[ "$got" = "echo from the extension /x" ] && echo "ok   extern in a Worker" || fail "extern: $got"
stop

# A78: Fail Text and Random left at a server's entry
"$rana" bundle --target workers --out "$work/random" "$root/tests/serve/random.rana" || exit 1
dev "$work/random"
r=$(curl -s http://127.0.0.1:$port/range); a=$(curl -s http://127.0.0.1:$port/); b=$(curl -s http://127.0.0.1:$port/)
f=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$port/fail)
sleep 0.5
[ "$r" = True ] && [ -n "$a" ] && [ "$a" != "$b" ] && echo "ok   Random at a server's entry, a new seed for each request ($a, $b)" || fail "Random: $r $a $b"
[ "$f" = 500 ] && grep -qF 'GET /fail: failed: "boom"' "$work/log" && echo "ok   Fail Text at a server's entry: 500, failed: \"boom\" in the log" || fail "Fail Text: $f"
stop

"$rana" bundle --target workers --out "$work/wasi" "$root/tests/serve/wasi.rana" 2> "$work/e"; c=$?
[ $c = 2 ] && grep -q E0814 "$work/e" && echo "ok   E0814 for a module with WASI imports (exit 2)" || fail "E0814: exit $c $(cat "$work/e")"

[ $status = 0 ] && echo "workers: all passed" || { echo "workers: FAIL"; grep -v "^ " "$work/log" | tail -30; }
exit $status
