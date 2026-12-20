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
RANA_HTTP_TIMEOUT_MS=1000 "$rana" run "$root/tests/http/client.rncl" > "$work/out.txt" 2> "$work/err.txt"
code=$?
if [ $code = 0 ] && diff -u "$root/tests/http/client.out" "$work/out.txt"; then echo "http: all passed"
else echo "http: FAIL (exit $code)"; cat "$work/err.txt"; exit 1; fi
# the browser build (fetch), when it is there (tools/dist-browser.sh target/browser-dist)
if [ -f "$root/target/browser-dist/rana.js" ]; then node "$root/tests/http/browser.mjs" "$root/target/browser-dist" || exit 1; fi
