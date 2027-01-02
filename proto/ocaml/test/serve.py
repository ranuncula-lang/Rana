#!/usr/bin/env python3
"""`rana serve` beyond tools/test-serve.sh: the forms of HTTP/1.1, and the child processes that evaluate the requests.

usage: serve.py COMMAND..."""
import os, re, signal, socket, subprocess, sys, tempfile, threading, time

PROGRAM = r'''project { entry: Main.handler, },
loop: Num -> Num,
loop: \n. strict n (loop (+ n 1)),
handler: Request -> Eff {Io} Response,
handler: \req. case Request.url req
  | "/echo" -> pure (Response 200 [(Pair "x-method" (Request.method req))] (Request.body req))
  | "/headers" -> pure (Response 200 [] (Bytes.of-text (inspect (Request.headers req))))
  | "/length" -> pure (Response 200 [] (Bytes.of-text (inspect (length (Request.body req)))))
  | "/sleep" -> do { r <- Fail.catch (\e. Run 1 "" "") (Io.run "sleep" ["0.4"] ""), pure (Response 200 [] (Bytes.of-text "slept")), }
  | "/loop" -> do { Io.print "before the loop", pure (Response (loop 0) [] (Bytes.of-text "")), }
  | "/304" -> pure (Response 304 [] (Bytes.of-text "dropped"))
  | "/close" -> pure (Response 200 [(Pair "Connection" "close") (Pair "Content-Length" "99")] (Bytes.of-text "bye"))
  | u -> pure (Response 200 [] (Bytes.of-text u)),
'''
failures = 0


def report(name, ok, shown=""):
    global failures
    failures += not ok
    print(f"ok   {name}" if ok else f"FAIL {name}: {shown!r}"[:600], flush=True)


def connect():
    return socket.create_connection(("127.0.0.1", port), 20)


def response(f, head=False):
    """(status, headers, body) of the next response, or None at the end"""
    line = f.readline()
    if not line:
        return None
    status, fields = int(line.split()[1]), {}
    while (l := f.readline()) != b"\r\n":
        k, v = l.decode().rstrip("\r\n").split(": ", 1)
        fields[k.lower()] = v
    return status, fields, b"" if head else f.read(int(fields.get("content-length", 0)))


def raw(*parts, head=False, pause=0.05):
    """the responses to these bytes, until the server closes the connection"""
    with connect() as s:
        for p in parts:
            s.sendall(p)
            if len(parts) > 1:
                time.sleep(pause)
        s.shutdown(socket.SHUT_WR) if b"close" not in b"".join(parts).lower() else None
        f, got = s.makefile("rb"), []
        while r := response(f, head):
            got.append(r)
        return got


def expect(name, status, body, *parts, **k):
    try:
        r = raw(*parts, **k)
    except OSError as e:
        return report(name, False, e)
    report(name, len(r) == 1 and r[0][0] == status and (body is None or r[0][2] == body), r)


H = b"Host: x\r\nConnection: close\r\n"


def forms():
    expect("a body with a length", 200, b"abc", b"POST /echo HTTP/1.1\r\n" + H + b"Content-Length: 3\r\n\r\nabc")
    chunked = b"POST /echo HTTP/1.1\r\n" + H + b"Transfer-Encoding: chunked\r\n\r\n3;x=1\r\nabc\r\nA\r\n0123456789\r\n0\r\nx: y\r\n\r\n"
    expect("a chunked body", 200, b"abc0123456789", chunked)
    expect("byte by byte", 200, b"abc0123456789", *[chunked[i:i + 1] for i in range(len(chunked))], pause=0.001)
    expect("a URL with a host", 200, b"/a?b=c", b"GET http://x:1/a?b=c#d HTTP/1.1\r\n" + H + b"\r\n")
    expect("only a query after the host", 200, b"/?b", b"GET http://x?b HTTP/1.1\r\n" + H + b"\r\n")
    expect("headers", 200, '[(Pair "host" "x") (Pair "connection" "close") (Pair "a" "é, 1") (Pair "a" "")]'.encode(),
           b"GET /headers HTTP/1.1\r\n" + H + b"A: \xe9, 1 \r\na:\r\n\r\n")
    for name, status, text in [
        ("a line feed alone", 400, b"GET / HTTP/1.1\n" + H + b"\r\n"),
        ("no host", 400, b"GET / HTTP/1.1\r\nConnection: close\r\n\r\n"),
        ("two hosts", 400, b"GET / HTTP/1.1\r\nHost: y\r\n" + H + b"\r\n"),
        ("two lengths", 400, b"POST / HTTP/1.1\r\n" + H + b"Content-Length: 3\r\nContent-Length: 4\r\n\r\nabcd"),
        ("a length with a sign", 400, b"POST / HTTP/1.1\r\n" + H + b"Content-Length: +3\r\n\r\nabc"),
        ("a length and chunks", 400, b"POST / HTTP/1.1\r\n" + H + b"Content-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"),
        ("another encoding", 501, b"POST / HTTP/1.1\r\n" + H + b"Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n"),
        ("a bad chunk", 400, b"POST / HTTP/1.1\r\n" + H + b"Transfer-Encoding: chunked\r\n\r\n-1\r\n\r\n"),
        ("a header with a space before the colon", 400, b"GET / HTTP/1.1\r\n" + H + b"a : b\r\n\r\n"),
        ("a folded header", 400, b"GET / HTTP/1.1\r\n" + H + b"a: b\r\n c\r\n\r\n"),
        ("no URL", 400, b"GET HTTP/1.1\r\n" + H + b"\r\n"),
        ("HTTP/2.0", 505, b"GET / HTTP/2.0\r\n" + H + b"\r\n"),
        ("long headers", 431, b"GET / HTTP/1.1\r\n" + H + b"a: " + b"x" * 300000 + b"\r\n\r\n"),
        ("a chunked body over --max-body", 413, b"POST / HTTP/1.1\r\n" + H + b"Transfer-Encoding: chunked\r\n\r\nfffffff\r\n")]:
        expect(name, status, None, text)
    r = raw(b"GET /1 HTTP/1.1\r\nHost: x\r\n\r\nPOST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhiGET /3 HTTP/1.1\r\n" + H + b"\r\n")
    report("three requests at once on a connection", [x[2] for x in r] == [b"/1", b"hi", b"/3"], r)
    r = raw(b"HEAD /abc HTTP/1.1\r\n" + H + b"\r\n", head=True)
    report("HEAD gives the length only", len(r) == 1 and r[0][1].get("content-length") == "4", r)
    r = raw(b"GET /304 HTTP/1.1\r\n" + H + b"\r\n")
    report("304 has neither body nor length", len(r) == 1 and r[0][0] == 304 and "content-length" not in r[0][1], r)
    r = raw(b"GET /close HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nX: close\r\n\r\n")
    report("a response that closes the connection", [x[2] for x in r] == [b"bye"], r)
    with connect() as s:
        f = s.makefile("rb")
        s.sendall(b"GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
        a = response(f)
        s.sendall(b"GET /x HTTP/1.0\r\n\r\n")
        b = response(f)
        report("HTTP/1.0", a[2] == b"/" and a[1].get("connection") == "keep-alive" and b[2] == b"/x" and not f.read(), (a, b))
    with connect() as s:
        f = s.makefile("rb")
        s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
        a = f.readline() + f.readline()
        s.sendall(b"ok")
        b = response(f)
        report("100-continue", a == b"HTTP/1.1 100 Continue\r\n\r\n" and b[2] == b"ok", (a, b))
    big = os.urandom(1 << 20) * 9
    r = raw(b"POST /echo HTTP/1.1\r\n" + H + b"Content-Length: %d\r\n\r\n" % len(big) + big)
    report("9 MB there and back", len(r) == 1 and r[0][2] == big, [x[:2] for x in r])


def children(pid):
    found = []
    for p in filter(str.isdigit, os.listdir("/proc")):
        try:
            if int(open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()[1]) == pid:
                found.append(int(p))
        except OSError:
            pass
    return found


def get(path):
    return raw(b"GET %s HTTP/1.1\r\n" % path.encode() + H + b"\r\n")


def processes():
    got, threads = [], []
    start = time.time()
    for _ in range(100):
        t = threading.Thread(target=lambda: got.append(get("/sleep")[0][2]))
        t.start()
        threads.append(t)
    [t.join() for t in threads]
    most = max(32, 8 * os.cpu_count())
    report("100 requests that sleep 0.4 s, at once", got == [b"slept"] * 100 and time.time() - start < 6, (len(got), time.time() - start))
    if not os.path.isdir("/proc/self"):
        return
    report("the processes are limited, and kept", 1 <= len(children(server.pid)) <= most, len(children(server.pid)))
    t = time.time()
    r = get("/loop")
    report("a request over the time limit", r[0][0] == 500 and 2.9 < time.time() - t < 6, (r, time.time() - t))
    time.sleep(0.3)
    report("what it had printed comes out", open(out).read() == "before the loop", open(out).read())
    result = []
    t = threading.Thread(target=lambda: result.append(get("/loop")))
    before = {p: cpu(p) for p in children(server.pid)}
    t.start()
    time.sleep(1)
    busy = max(children(server.pid), key=lambda p: cpu(p) - before.get(p, 0))
    os.kill(busy, signal.SIGKILL)
    t.join()
    report("a process that is killed", result[0][0][0] == 500 and "GET /loop: the process of the request was ended by SIGKILL" in open(err).read(),
           (result, open(err).read()[-300:]))
    report("the server goes on", get("/after")[0][2] == b"/after")
    s = connect()
    s.sendall(b"GET /loop HTTP/1.1\r\n" + H + b"\r\n")
    time.sleep(0.3)
    left = children(server.pid)
    server.send_signal(signal.SIGTERM)
    code = server.wait(5)
    time.sleep(0.3)
    alive = [p for p in left if os.path.exists(f"/proc/{p}") and "rana" in open(f"/proc/{p}/cmdline").read()]
    report("SIGTERM ends the server and its processes", code == -signal.SIGTERM and left and not alive, (code, left, alive))


def cpu(pid):
    try:
        return int(open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[11])
    except OSError:
        return 0


def start(*options):
    """the server with these options; its port in `port`"""
    global server, port
    with open(out, "wb") as o, open(err, "wb") as e:
        server = subprocess.Popen([*sys.argv[1:], "serve", "--port", "0", "--timeout", "3", *options, source], stdout=o, stderr=e)
    for _ in range(200):
        if m := re.search(r"listening on http://127.0.0.1:(\d+)", open(err).read()):
            port = int(m[1])
            return
        if server.poll() is not None:
            sys.exit("FAIL the server did not start: " + open(err).read())
        time.sleep(0.1)
    sys.exit("FAIL the server did not start in 20 s")


def limited():
    """--max-children"""
    for n in (1, 3):
        start("--max-children", str(n))
        try:
            got, most, begin = [], 0, time.time()
            threads = [threading.Thread(target=lambda: got.append(get("/sleep")[0][2])) for _ in range(6)]
            [t.start() for t in threads]
            while any(t.is_alive() for t in threads):
                most = max(most, len(children(server.pid))) if os.path.isdir("/proc/self") else n
                time.sleep(0.02)
            took = time.time() - begin
            report(f"--max-children {n}: 6 requests that sleep 0.4 s", got == [b"slept"] * 6 and most == n and 2.4 / n <= took < 2.4 / n + 2,
                   (got, most, took))
            if n == 1:
                # the only child is busy until the time limit; the next request gets another one
                t = threading.Thread(target=lambda: get("/loop"))
                t.start()
                time.sleep(0.5)
                begin = time.time()
                r = get("/after")
                report("--max-children 1: a request waits for the child", r[0][2:] == (b"/after",) and 1.5 < time.time() - begin < 3, (r, time.time() - begin))
                t.join()
                results = []
                threads = [threading.Thread(target=lambda: results.append(get("/loop")[0][0])) for _ in range(2)]
                [(t.start(), time.sleep(0.2)) for t in threads]
                [t.join() for t in threads]
                report("--max-children 1: a request that waited too long", results == [500, 500], results)
        finally:
            server.kill()
            server.wait()
    for v in ("0", "-1", "257", "x", "1.5", ""):
        r = subprocess.run([*sys.argv[1:], "serve", "--max-children", v, source], capture_output=True, text=True, timeout=20)
        want = f"[E0819]: invalid value for --max-children: {v} (a whole number from 1 to 256)"
        report(f"--max-children {v!r}", r.returncode == 2 and want in r.stderr, (r.returncode, r.stderr))


with tempfile.TemporaryDirectory() as folder:
    source, out, err = f"{folder}/s.rana", f"{folder}/out", f"{folder}/err"
    with open(source, "w") as f:
        f.write(PROGRAM)
    start()
    try:
        forms()
        processes()
    finally:
        server.kill()
    limited()
sys.exit(failures != 0)
