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

# #4, #5, #6, #7, Q4: --timeout, --max-body, --max-memory, invalid response headers, status 205
cat <<'EOF' > "$work/harden.rana"
project { entry: Main.handler, },
loop: Num -> Num,
loop: \n. strict n (loop (+ n 1)),
handler: Request -> Eff {} Response,
handler: \req. case Request.url req
  | "/loop" -> pure (Response (loop 0) [] (Bytes.of-text ""))
  | "/mem" -> pure (Response 200 [] (Bytes.of-text (Text.repeat 200000000 "a")))
  | "/bad-hdr-val" -> pure (Response 200 [(Pair "x" "a\nb")] (Bytes.of-text "ok"))
  | "/bad-hdr-name" -> pure (Response 200 [(Pair "x a:b" "1")] (Bytes.of-text "ok"))
  | "/bad-hdr-empty" -> pure (Response 200 [(Pair "" "1")] (Bytes.of-text "ok"))
  | "/bad-hdr-jp" -> pure (Response 200 [(Pair "x" "あ")] (Bytes.of-text "ok"))
  | "/reset" -> pure (Response 205 [] (Bytes.of-text "dropped"))
  | _ -> pure (Response 200 [] (Bytes.of-text "ok")),
EOF
"$rana" serve --port 18793 --timeout 1 --max-body 100 --max-memory 50M "$work/harden.rana" >> "$work/out3" 2>> "$work/err3" & pids="$pids $!"
wait_for http://127.0.0.1:18793/ || { echo "harden server did not start"; cat "$work/err3"; exit 1; }

# #4: 4 looping requests do not block / and time out with 500 (R0015)
ljobs=""
for i in 1 2 3 4; do curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18793/loop > "$work/loop$i" & ljobs="$ljobs $!"; done
sleep 0.2
t0=$(now); ok_body=$(curl -s http://127.0.0.1:18793/); t1=$(now)
wait $ljobs
ms=$((t1 - t0))
[ "$ok_body" = "ok" ] && [ $ms -lt 500 ] && [ "$(cat "$work/loop1")" = "500" ] && grep -qF "R0015" "$work/err3" \
  && echo "ok   --timeout cancels loops (500, R0015) without blocking / (${ms} ms)" || fail "timeout: ok=$ok_body ms=$ms loop1=$(cat "$work/loop1") err=$(cat "$work/err3")"

# #5: --max-memory gives 500 (R0001) and server keeps responding
mcode=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18793/mem)
after=$(curl -s http://127.0.0.1:18793/)
[ "$mcode" = "500" ] && [ "$after" = "ok" ] && grep -qF "R0001" "$work/err3" \
  && echo "ok   --max-memory gives 500 (R0001) and recovers" || fail "max-memory: code=$mcode after=$after"

# #6: --max-body returns 413 for >100 bytes and 200 for <=100 bytes
c_big=$(curl -s -o /dev/null -w '%{http_code}' -X POST -d "$(printf '%150s' | tr ' ' a)" http://127.0.0.1:18793/)
c_ok=$(curl -s -o /dev/null -w '%{http_code}' -X POST -d "hello" http://127.0.0.1:18793/)
[ "$c_big" = "413" ] && [ "$c_ok" = "200" ] && echo "ok   --max-body: 413 over limit, 200 within limit" || fail "max-body: big=$c_big ok=$c_ok"

# #7: invalid response header name/value returns 500 and logs R0014
for path in /bad-hdr-val /bad-hdr-name /bad-hdr-empty /bad-hdr-jp; do
  hc=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:18793$path")
  [ "$hc" = "500" ] && grep -qF "GET $path: runtime error [R0014]" "$work/err3" \
    && echo "ok   invalid response header $path: 500 (R0014)" || fail "bad header $path: code=$hc"
done

# Q4: status 205 has no body
r205=$(curl -s -w '\n%{http_code}:%{size_download}' http://127.0.0.1:18793/reset | tail -1)
[ "$r205" = "205:0" ] && echo "ok   status 205 has no body" || fail "status 205: $r205"

# 0.16.2 (adversarial 4, 5): with the default settings, requests that keep memory (a sum of an infinite list held
# by a top-level name) end with 500 (R0001, the default memory limit is below what the heap may use) while / keeps
# answering; and a request whose body stops coming is logged with the reason (adversarial, "null")
cat <<'EOF' > "$work/heavy.rana"
project { entry: Main.handler, },
nats: List Num,
nats: List.iterate (\x. + x 1) 0,
spin: Num -> Num,
spin: \n. case < n 1
  | True -> 0
  | False -> spin (- n 1),
handler: Request -> Eff {} Response,
handler: \req. case Request.url req
  | "/inf" -> pure (Response 200 [] (Bytes.of-text (display (fold + 0 nats))))
  | "/spin" -> pure (Response 200 [] (Bytes.of-text (display (spin 100000))))
  | "/len" -> pure (Response 200 [] (Bytes.of-text (display (length (Request.body req)))))
  | _ -> pure (Response 200 [] (Bytes.of-text "ok")),
EOF
"$rana" serve --port 18794 --timeout 600 "$work/heavy.rana" >> "$work/out4" 2>> "$work/err4" & pids="$pids $!"
wait_for http://127.0.0.1:18794/ || { echo "heavy server did not start"; cat "$work/err4"; exit 1; }
node -e '
const net = require("net");
const s = net.connect(18794, "127.0.0.1", () => s.write("POST /len HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n0123456789"));
s.on("data", () => {}); s.on("error", () => {}); s.on("close", () => process.exit(0)); setTimeout(() => process.exit(0), 60000);' & stalled=$!
hjobs=""; h0=$(now)
for i in 1 2 3; do curl -s -m 600 -o /dev/null -w '%{http_code}' http://127.0.0.1:18794/inf > "$work/inf$i" & hjobs="$hjobs $!"; done
slowest=0; answered=0; polls=0
while [ $polls -lt 120 ] && ! { [ -s "$work/inf1" ] && [ -s "$work/inf2" ] && [ -s "$work/inf3" ]; }; do
  t0=$(now); b=$(curl -s -m 30 http://127.0.0.1:18794/); t1=$(now)
  [ "$b" = ok ] && answered=$((answered + 1)); ms=$((t1 - t0)); [ $ms -gt $slowest ] && slowest=$ms
  polls=$((polls + 1)); sleep 2
done
wait $hjobs
heavy_ms=$(( $(now) - h0 ))
# (this server's timeout is 600 seconds: they end by the memory limit, R0001. On x86_64 with 4 cores the JVM version
# takes about 14 s and / waits 2 s at most, the native version, whose collector is slower, about 60 s and 9 s)
[ "$(cat "$work/inf1")$(cat "$work/inf2")$(cat "$work/inf3")" = 500500500 ] && [ "$answered" = "$polls" ] && [ $slowest -lt 15000 ] \
  && [ $heavy_ms -lt 90000 ] \
  && [ "$(grep -c 'GET /inf: runtime error \[R0001\]' "$work/err4")" = 3 ] \
  && echo "ok   default memory limit: 3 requests that keep memory get 500 (R0001) in ${heavy_ms} ms; / answered $answered times (slowest ${slowest} ms)" \
  || fail "default memory limit: inf=$(cat "$work/inf1" "$work/inf2" "$work/inf3" | tr '\n' ' ') in ${heavy_ms} ms, answered=$answered/$polls slowest=$slowest $(cat "$work/err4")"
# right after the heavy requests, light ones (100,000 steps: they reach the memory check) get 200
light=""; for i in 1 2 3 4 5; do light="$light$(curl -s -m 20 -o /dev/null -w '%{http_code}' http://127.0.0.1:18794/spin) "; done
[ "$light" = "200 200 200 200 200 " ] && echo "ok   light requests right after the heavy ones: $light" || fail "light requests after heavy ones: $light"
# the same with a low limit, where the heavy request fails at once (adversarial: light ones kept failing for 45 s)
"$rana" serve --port 18795 --max-memory 300M "$work/heavy.rana" >> "$work/out5" 2>> "$work/err5" & pids="$pids $!"
wait_for http://127.0.0.1:18795/ || { echo "the server with --max-memory 300M did not start"; cat "$work/err5"; exit 1; }
for round in 1 2 3; do
  h=$(curl -s -m 120 -o /dev/null -w '%{http_code}' http://127.0.0.1:18795/inf)
  t0=$(now); l=$(curl -s -m 20 -o /dev/null -w '%{http_code}' http://127.0.0.1:18795/spin); t1=$(now)
  [ "$h" = 500 ] && [ "$l" = 200 ] && [ $((t1 - t0)) -lt 5000 ] \
    && echo "ok   --max-memory 300M, round $round: heavy 500, the light request right after it 200 ($((t1 - t0)) ms)" \
    || fail "--max-memory 300M, round $round: heavy $h, light $l ($((t1 - t0)) ms) $(tail -3 "$work/err5")"
done
wait $stalled
# (the reason after the colon is the platform's: "the connection was closed" on the JVM, "connection closed before
# all data received" in the native version)
grep -qF "rana serve: POST /len: the request did not come in whole (the client stopped sending, or it took longer than 30 seconds): " "$work/err4" \
  && echo "ok   a request whose body stops is logged with the reason" || fail "stalled body: $(grep /len "$work/err4")"

[ $status = 0 ] && echo "serve: all passed" || { echo "serve: FAIL"; cat "$work/err"; cat "$work/err3"; }
exit $status
