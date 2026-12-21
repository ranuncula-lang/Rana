#!/bin/sh
# rana serve (A72-6) with tests/serve/app.rana, against tests/http/server.mjs for Http.send: the answers to
# tests/serve/requests.sh (tests/serve/serve.out); a slow request does not hold up others; 20 requests at once that
# print 40 lines each do not mix their lines; Fail, Io.exit and a bad status give 500 with the reason on standard
# error only; E0574 for a program that is not a server, E0811 for a port in use. RANA_JVM: the launcher to test.
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
rana=${RANA_JVM:-$root/tools/rana-jvm}
port=18790
work=$(mktemp -d)
pids=""
trap 'kill $pids 2>/dev/null; rm -rf "$work"' EXIT
status=0
fail() { echo "FAIL $1"; status=1; }
now() { node -e "console.log(Date.now())"; }
wait_for() { i=0; until curl -s -o /dev/null "$1"; do i=$((i + 1)); [ $i -gt 300 ] && return 1; sleep 0.1; done; }
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 -days 1 -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
node "$root/tests/http/server.mjs" 18788 "$work/key.pem" "$work/cert.pem" & pids="$pids $!"
wait_for http://127.0.0.1:18788/data.txt || { echo "the test server did not start"; exit 1; }
TZ=Asia/Tokyo "$rana" serve --port $port "$root/tests/serve/app.rana" >> "$work/out" 2>> "$work/err" & pids="$pids $!"
wait_for http://127.0.0.1:$port/ || { echo "rana serve did not start"; cat "$work/err"; exit 1; }

sh "$root/tests/serve/requests.sh" http://127.0.0.1:$port > "$work/answers"
diff -u "$root/tests/serve/serve.out" "$work/answers" && echo "ok   answers" || fail "answers"

# a request waiting for Http.send does not hold up another
curl -s -o "$work/slow" http://127.0.0.1:$port/slow & slow=$!
sleep 0.2
t0=$(now); curl -s -o /dev/null http://127.0.0.1:$port/; t1=$(now)
wait $slow
ms=$((t1 - t0))
[ $ms -lt 500 ] && [ "$(cat "$work/slow")" = "slow" ] && echo "ok   a slow request does not hold up others (${ms} ms)" || fail "concurrency (${ms} ms, $(cat "$work/slow"))"

# lines of requests running at once are not mixed (the lines written after this point)
before=$(wc -l < "$work/out" | tr -d " ")
n=1; jobs=""
while [ $n -le 20 ]; do curl -s -o /dev/null http://127.0.0.1:$port/lines/$n & jobs="$jobs $!"; n=$((n + 1)); done
wait $jobs
sleep 0.2
tail -n +$((before + 1)) "$work/out" > "$work/lines"
whole=$(grep -cE '^/lines/[0-9]+ line [0-9]+ of a request that prints many lines$' "$work/lines")
all=$(wc -l < "$work/lines" | tr -d " ")
if [ "$whole" = 800 ] && [ "$all" = 800 ]; then echo "ok   800 lines from 20 requests at once, none mixed"
else fail "lines ($whole whole of $all)"; grep -vE '^/lines/[0-9]+ line [0-9]+ of a request that prints many lines$' "$work/lines" | od -c | head -20; fi

for want in "rana serve: GET /fail: failed: HttpStatus 404" "rana serve: GET /exit: runtime error [R0012]: Io.exit 3 cannot end a request" \
            "rana serve: GET /bad-status: runtime error [R0011]: the status of the response is 99"; do
  grep -qF "$want" "$work/err" && echo "ok   standard error: $want" || fail "standard error lacks: $want"
done

# A78: Fail Text and Random left at a server's entry
"$rana" serve --port 18792 "$root/tests/serve/random.rana" >> "$work/out2" 2>> "$work/err2" & pids="$pids $!"
wait_for http://127.0.0.1:18792/range || { echo "rana serve of random.rana did not start"; cat "$work/err2"; exit 1; }
r=$(curl -s http://127.0.0.1:18792/range); a=$(curl -s http://127.0.0.1:18792/); b=$(curl -s http://127.0.0.1:18792/)
f=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18792/fail)
sleep 0.2
[ "$r" = True ] && [ -n "$a" ] && [ "$a" != "$b" ] && echo "ok   Random at a server's entry, a new seed for each request ($a, $b)" || fail "Random: $r $a $b"
[ "$f" = 500 ] && grep -qF 'rana serve: GET /fail: failed: "boom"' "$work/err2" && echo "ok   Fail Text at a server's entry: 500, failed: \"boom\"" || fail "Fail Text: $f $(cat "$work/err2")"

"$rana" serve --port 18791 "$root/tests/programs/01-numbers.rana" > /dev/null 2> "$work/e1"; c=$?
[ $c = 2 ] && grep -q E0574 "$work/e1" && echo "ok   E0574 (exit 2)" || fail "E0574: exit $c $(cat "$work/e1")"
"$rana" serve --port $port "$root/tests/serve/hello.rana" > /dev/null 2> "$work/e2"; c=$?
[ $c = 2 ] && grep -q E0811 "$work/e2" && echo "ok   E0811 for a port in use (exit 2)" || fail "E0811: exit $c $(cat "$work/e2")"

[ $status = 0 ] && echo "serve: all passed" || { echo "serve: FAIL"; cat "$work/err"; }
exit $status
