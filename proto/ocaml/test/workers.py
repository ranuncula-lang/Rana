#!/usr/bin/env python3
"""A Worker of `rana bundle` in `wrangler dev`, on this machine, gives the same answers as `rana serve`: what the program
file must carry between hosts with other integers, runs that fail and the requests after them, and Http.send in requests
that run at the same time. Beside tools/test-workers.sh.

usage: workers.py COMMAND... (WRANGLER: the command of wrangler, by default `npx --yes wrangler@4`)"""
import sys

sys.path.pop(0)  # this folder has an http.py
import concurrent.futures, http.server, os, shlex, signal, subprocess, tempfile, threading, time
import urllib.error, urllib.request

PROGRAM = r'''project { entry: Main.handler, },
origin: "http://127.0.0.1:ORIGIN",

; numbers on both sides of what an integer of 31 or 63 bits holds, and others that are not whole
numbers: List Num,
numbers: [0 1 -1 536870911 536870912 -536870912 1073741823 1073741824 -1073741824 -1073741825 2147483648
  4611686018427387903 4611686018427387904 -4611686018427387904 -4611686018427387905 9223372036854775808
  123456789012345678901234567890123456789 -99999999999999999999999999999999 0.1 -2.5 1e-30 12345678901234567890.0123456789],
products: List Num,
products: map (\n. + 1 (* n (* n n))) numbers,
size: Num -> Text,
size: \n. case n | 1073741824 -> "2^30" | 4611686018427387904 -> "2^62" | 0.1 -> "a tenth" | _ -> "other",

type Shape:
  | Circle Num
  | Rect (width Num) (height Num)
  | Empty
  derive = inspect,
shapes: List Shape,
shapes: [(Circle 2) (Rect 3 4) Empty],

squares: List Num,
squares: map (\n. * n n) [1 .. 100],
deep: Num -> Num,
deep: \n. case n | 0 -> 0 | _ -> + 1 (deep (- n 1)),
endless: Num -> Num,
endless: \n. + 1 (endless (+ n 1)),
; fails, each time that it is needed
self: List Num,
self: [(fold + 0 self)],

get: Text -> Eff {Http (Fail Error)} Text,
get: \p. Http.get-text (cat origin p),
many: Num -> Eff {Http (Fail Error)} Num,
many: \n. case n
  | 0 -> pure 0
  | _ -> do { t <- get "/\(n)", r <- many (- n 1), pure (+ r (length t)), },

answer: Text -> Eff {Http Io (Fail Error)} Text,
answer: \u. case u
  | "/numbers" -> pure (inspect numbers)
  | "/products" -> pure (inspect products)
  | "/size" -> pure (inspect (map size numbers))
  | "/shapes" -> pure (inspect shapes)
  | "/floats" -> pure (inspect [0.1f (Math.sqrt 2)])
  | "/text" -> pure (Text.join "," (Text.split "é" "aéb\u{1F600}é"))
  | "/regex" -> pure (inspect (Regex.find-all #re("[a-c]+[0-9]") "abc1 zz ca2"))
  | "/deep" -> pure (inspect (deep 100000))
  | "/endless" -> pure (inspect (endless 0))
  | "/self" -> pure (inspect self)
  | "/many" -> do { n <- many 30, pure (inspect n), }
  | "/caught" -> do { r <- Fail.to-result (get "/404"), pure (inspect r), }
  | _ -> do {
    a <- get (cat u "?slow"),
    b <- get u,
    pure "\(a)\(b)\(fold + 0 squares)",
  },

handler: Request -> Eff {Http Io (Fail Error)} Response,
handler: \req. do { t <- answer (Request.url req), pure (Response 200 [] (Bytes.of-text t)), },
'''


class Origin(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.endswith("?slow"):
            time.sleep(0.5)
        body = f"[{self.path}]".encode()
        self.send_response(404 if self.path == "/404" else 200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def get(port, path):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=60) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
    except OSError as e:
        return 0, str(e)


def report(name, ok, shown=""):
    global failures
    failures += not ok
    print(f"ok   {name}" if ok else f"FAIL {name}: {shown!r}"[:900], flush=True)


failures = 0
os.environ.update(WRANGLER_SEND_METRICS="false", WRANGLER_HIDE_BANNER="true", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
rana = sys.argv[1:]
origin = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin)
threading.Thread(target=origin.serve_forever, daemon=True).start()
SERVE, WORKER = 18791, 18792
with tempfile.TemporaryDirectory() as t:
    with open(f"{t}/app.rana", "w") as f:
        f.write(PROGRAM.replace("ORIGIN", str(origin.server_port)))
    made = subprocess.run([*rana, "bundle", "--target", "workers", "--out", f"{t}/worker", f"{t}/app.rana"])
    if made.returncode:
        sys.exit("FAIL bundle")
    log = {n: open(f"{t}/{n}", "w+") for n in ("serve", "wrangler")}
    wrangler = shlex.split(os.environ.get("WRANGLER", "npx --yes wrangler@4"))
    running = [
        subprocess.Popen([*rana, "serve", "--max-memory", "64M", "--port", str(SERVE), f"{t}/app.rana"],
                         stdout=log["serve"], stderr=log["serve"], start_new_session=True),
        subprocess.Popen([*wrangler, "dev", "--port", str(WORKER), "--ip", "127.0.0.1", "--inspector-port", "18793"],
                         cwd=f"{t}/worker", stdin=subprocess.DEVNULL, stdout=log["wrangler"], stderr=log["wrangler"],
                         start_new_session=True)]
    read = lambda n: open(f"{t}/{n}").read()
    try:
        for port, n in ((SERVE, "serve"), (WORKER, "wrangler")):
            end = time.time() + 90
            while get(port, "/size")[0] == 0:
                if time.time() > end:
                    sys.exit(f"FAIL {n} did not start\n{read(n)}")
                time.sleep(0.2)
        for p in ("numbers", "products", "size", "shapes", "floats", "text", "regex", "deep", "many", "caught"):
            a, b = get(SERVE, "/" + p), get(WORKER, "/" + p)
            report(p, a == b and a[0] == 200, (a, b))
        # twice, as the top-level values stay from one request to the next; then the Worker must still work
        for p, code in (("self", "R0004"), ("endless", "R0001")):
            got = [get(WORKER, "/" + p), get(WORKER, "/" + p), get(WORKER, "/products")]
            report(f"{p}: 500, twice", [s for s, _ in got] == [500, 500, 200], got)
            get(SERVE, "/" + p)
            time.sleep(0.3)
            lines = [[l.split(f"GET /{p}: ")[1].split("\x1b")[0].strip() for l in read(n).splitlines() if f"GET /{p}: " in l]
                     for n in ("serve", "wrangler")]
            report(f"{p}: the reason in the log", len(lines[1]) == 2 and {*lines[0]} == {*lines[1]} and code in lines[1][0], lines)
        t0 = time.time()
        with concurrent.futures.ThreadPoolExecutor(12) as pool:
            got = list(pool.map(lambda i: get(WORKER, f"/r{i}"), range(12)))
        took = time.time() - t0
        report("twelve requests at once, each with its own answer",
               got == [(200, f"[/r{i}?slow][/r{i}]328350") for i in range(12)], got)
        report(f"they do not wait for each other ({took:.1f} s)", took < 4, took)
    finally:
        for p in running:
            os.killpg(p.pid, signal.SIGTERM)
        for p in running:
            p.wait()
print("workers: all passed" if not failures else f"workers: {failures} failed")
sys.exit(bool(failures))
