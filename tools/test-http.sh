#!/bin/sh
# Http.send of the native rana (A72-3) against a local server (tests/http/server.mjs): statuses, redirects (20
# followed, 21 refused; 303 continues as GET), methods, headers and bodies, NetworkError for a refused connection, a
# timeout (shortened with RANA_HTTP_TIMEOUT_MS), an invalid certificate and a URL that is not http. The output is
# compared with tests/http/client.out. RANA_JVM: the launcher to test (default tools/rana-jvm). Then the browser
# build's Http.send under Node.js (tests/http/browser.mjs).
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
rana=${RANA_JVM:-$root/tools/rana-jvm}
work=$(mktemp -d)
trap 'kill $server 2>/dev/null; rm -rf "$work"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 -days 1 -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
node "$root/tests/http/server.mjs" 18788 "$work/key.pem" "$work/cert.pem" &
server=$!
i=0
until curl -s -o /dev/null http://127.0.0.1:18788/data.txt; do i=$((i + 1)); [ $i -gt 100 ] && { echo "the test server did not start"; exit 1; }; sleep 0.1; done
RANA_HTTP_TIMEOUT_MS=1000 "$rana" run "$root/tests/http/client.rana" > "$work/out.txt" 2> "$work/err.txt"
code=$?
if [ $code = 0 ] && diff -u "$root/tests/http/client.out" "$work/out.txt"; then echo "http: all passed"
else echo "http: FAIL (exit $code)"; cat "$work/err.txt"; exit 1; fi
# #8: cross-origin redirect drops authorization, cookie and proxy-authorization; same-origin keeps them
cat <<'EOF' > "$work/redir_servers.mjs"
import { createServer } from "node:http";
const pA = 18794, pB = 18795;
const show = (req) => JSON.stringify({
  auth: req.headers["authorization"] ?? null,
  cookie: req.headers["cookie"] ?? null,
  pauth: req.headers["proxy-authorization"] ?? null,
  custom: req.headers["x-keep"] ?? null,
});
createServer((req, res) => {
  if (req.url === "/cross") { res.statusCode = 302; res.setHeader("Location", `http://localhost:${pB}/target`); res.end(); }
  else if (req.url === "/same") { res.statusCode = 302; res.setHeader("Location", "/target"); res.end(); }
  else { res.end(show(req)); }
}).listen(pA, "127.0.0.1");
createServer((req, res) => res.end(show(req))).listen(pB, "127.0.0.1");
EOF
node "$work/redir_servers.mjs" &
rpid=$!
trap 'kill $server $rpid 2>/dev/null; rm -rf "$work"' EXIT
i=0
until curl -s -o /dev/null http://127.0.0.1:18794/target; do i=$((i + 1)); [ $i -gt 100 ] && { echo "redir server failed"; exit 1; }; sleep 0.1; done
cat <<'EOF' > "$work/redir.rana"
project { entry: Main.main, },
hs: [(Pair "authorization" "Bearer SECRET") (Pair "cookie" "sid=1") (Pair "proxy-authorization" "Basic X") (Pair "x-keep" "yes")],
body-of: Result Error Response -> Text,
body-of: \r. case r | Ok resp -> (case Bytes.to-text (Response.body resp) | Ok t -> t | Err _ -> "?") | Err e -> inspect e,
main: do {
  r1 <- Http.send (Request "GET" "http://127.0.0.1:18794/cross" hs (Bytes.of [])),
  Io.println (body-of r1),
  r2 <- Http.send (Request "GET" "http://127.0.0.1:18794/same" hs (Bytes.of [])),
  Io.println (body-of r2),
},
EOF
"$rana" run "$work/redir.rana" > "$work/redir.out" 2> "$work/redir.err"
want_cross='{"auth":null,"cookie":null,"pauth":null,"custom":"yes"}'
want_same='{"auth":"Bearer SECRET","cookie":"sid=1","pauth":null,"custom":"yes"}'
if [ "$(sed -n '1p' "$work/redir.out")" = "$want_cross" ] && [ "$(sed -n '2p' "$work/redir.out")" = "$want_same" ]; then
  echo "ok   cross-origin redirect drops credentials; same-origin keeps them"
else
  echo "FAIL cross-origin redirect"; cat "$work/redir.out"; cat "$work/redir.err"; exit 1
fi
# the browser build (fetch), when it is there (tools/dist-browser.sh target/browser-dist)
if [ -f "$root/target/browser-dist/rana.js" ]; then node "$root/tests/http/browser.mjs" "$root/target/browser-dist" || exit 1; fi
