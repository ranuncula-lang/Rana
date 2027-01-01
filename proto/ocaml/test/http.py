#!/usr/bin/env python3
"""Http.send of the native version beyond tools/test-http.sh: the forms a response can have, redirects, the time limit,
long bodies, TLS with good and bad certificates, and proxies. usage: http.py [--fetch] COMMAND...
--fetch: the version on Node.js, where fetch words its failures in its own way. Needs OpenSSL."""
import argparse, base64, os, socket, ssl, subprocess, tempfile, threading, time

PROGRAM = r"""
project { entry: Main.main, },
text: \b. case Bytes.to-text b
  | Ok t -> t
  | Err _ -> inspect b,
size-or: \b. case < (length b) 200
  | True -> text b
  | False -> inspect (length b),
show: \r. do {
  hs <- pure (Text.join " " (map (\h. "\(Pair.first h)=\(Pair.second h)") (Response.headers r))),
  Io.println "\(Response.status r) [\(hs)] \(size-or (Response.body r))",
},
main: do {
  a <- Io.args,
  hs <- pure (case List.get 3 a
    | Some h -> [(Pair "X-Given" h)]
    | None -> []),
  n <- pure (get-or 0 (Text.to-num (get-or "" (List.get 2 a)))),
  r <- Http.send (Request (get-or "" (List.get 0 a)) (get-or "" (List.get 1 a)) hs (Bytes.of-text (Text.repeat n "x"))),
  case r
    | Ok x -> show x
    | Err e -> Io.println (inspect e),
},
"""

OK = b"HTTP/1.1 200 OK\r\n"
LONG = 20_000_000
# path -> the bytes of the response; a number is a pause in seconds
ANSWERS = {
    "/length": [OK + b"Content-Length: 5\r\n\r\nhello and more"],
    "/close": [OK + b"\r\nhello"],
    "/chunked": [OK + b"Transfer-Encoding: chunked\r\n\r\n5\r\nhel", 0.1, b"lo\r\n1;x=y\r\n!\r\n0\r\nT: 1\r\n\r\n"],
    "/chunk-cut": [OK + b"Transfer-Encoding: chunked\r\n\r\n5\r\nhel"],
    "/chunk-bad": [OK + b"Transfer-Encoding: chunked\r\n\r\nzz\r\nhel"],
    "/cut": [OK + b"Content-Length: 50\r\n\r\nhello"],
    "/nothing": [],
    "/garbage": [b"SSH-2.0-x\r\n\r\n"],
    "/continue": [b"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: x\r\n\r\n" + OK + b"Content-Length: 2\r\n\r\nok"],
    "/no-content": [b"HTTP/1.1 204 No Content\r\nA: 1\r\n\r\n"],
    "/headers": [OK + b"b: 2\r\nA:  x y \r\nB: 1\r\nc: caf\xe9\r\nContent-Length: 0\r\n\r\n"],
    "/head": [OK + b"Content-Length: 5\r\n\r\n"],
    "/long": [OK + b"Content-Length: %d\r\n\r\n" % LONG, b"y" * LONG],
    "/drip": [OK + b"Content-Length: 99\r\n\r\n"] + [0.3, b"x"] * 20,
    "/silent": [20],
    "/a/b/relative": [b"HTTP/1.1 302 Found\r\nLocation: ../c?d#e\r\n\r\n"],
    "/a/c?d": [OK + b"\r\nthe right place"],
    "/other-scheme": [b"HTTP/1.1 302 Found\r\nLocation: ftp://x/\r\n\r\n"],
    "/bad-location": [b"HTTP/1.1 302 Found\r\nLocation: http://a b/\r\n\r\n"],
    "/no-location": [b"HTTP/1.1 302 Found\r\n\r\nhere"],
    "/%E3%81%82": [OK + b"\r\nencoded"],
}


def read_request(c):
    data = b""
    while b"\r\n\r\n" not in data:
        d = c.recv(65536)
        if not d:
            return None, b"", 0
        data += d
    head, body = data.split(b"\r\n\r\n", 1)
    path = head.split(b" ")[1].decode()
    length = next((int(l.split(b":")[1]) for l in head.split(b"\r\n") if l.lower().startswith(b"content-length:")), 0)
    return path, head, length - len(body)


def answer(c):
    path, head, missing = read_request(c)
    if path is None:
        return
    if path != "/early":
        while missing > 0:
            missing -= len(c.recv(1 << 20))
    given = [l.split(b": ", 1)[1] for l in head.split(b"\r\n") if l.startswith(b"X-Given")]
    steps = ANSWERS.get(path) or [OK + b"\r\n" + (b" ".join([b"got", *given]) if path in ("/early", "/post") else b"?" + path.encode())]
    for s in [] if path == "/nothing" else steps:
        time.sleep(s) if isinstance(s, float | int) else c.sendall(s)


def serve(wrap=lambda c: c):
    s = socket.create_server(("127.0.0.1", 0))

    def one(c):
        try:
            c = wrap(c)
            answer(c)
            if isinstance(c, ssl.SSLSocket):
                c.unwrap()
            else:
                c.shutdown(socket.SHUT_WR)
                while c.recv(1 << 20):
                    pass
        except OSError:
            pass
        finally:
            c.close()

    def loop():
        while True:
            threading.Thread(target=one, args=(s.accept()[0],), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()
    return s.getsockname()[1]


def proxy(asked, credentials=None, status="200 OK"):
    """a proxy that knows CONNECT only. The host proxied.invalid is this machine; `asked` gets the hosts"""
    s = socket.create_server(("127.0.0.1", 0))

    def pump(a, b):
        try:
            while d := a.recv(65536):
                b.sendall(d)
            b.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    def one(c):
        data = b""
        while b"\r\n\r\n" not in data:
            data += c.recv(1) or b"\r\n\r\n"
        words = data.decode().split()
        if words[:1] != ["CONNECT"]:
            return c.close()
        asked.append(words[1])
        wanted = credentials and "Proxy-Authorization: Basic " + base64.b64encode(credentials.encode()).decode()
        ok = not credentials or wanted.lower() in data.decode().lower()
        answer = status if ok else "407 Proxy Authentication Required"
        c.sendall(f"HTTP/1.1 {answer}\r\nX: y\r\n\r\n".encode())
        if answer[0] != "2":
            return c.close()
        u = socket.create_connection(("127.0.0.1", int(words[1].rsplit(":", 1)[1])))
        threading.Thread(target=pump, args=(c, u), daemon=True).start()
        pump(u, c)

    def loop():
        while True:
            threading.Thread(target=one, args=(s.accept()[0],), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()
    return s.getsockname()[1]


def certificates(folder):
    """ca.pem and CERT.pem with CERT.key: localhost, ip, name (of another host), untrusted, expired"""
    script = r"""
    for ca in ca other; do
      openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=$ca" -days 2 -keyout $ca.key -out $ca.pem \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
    done
    cert() { # NAME CA SUBJECT-ALT-NAME DAYS KEY...
      name=$1 ca=$2 alt=$3 days=$4 && shift 4
      openssl req -newkey "$@" -nodes -subj "/CN=$name" -keyout $name.key -out $name.csr
      printf "subjectAltName=$alt\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n" > ext
      openssl x509 -req -in $name.csr -CA $ca.pem -CAkey $ca.key -CAcreateserial -days $days -extfile ext -out $name.pem
    }
    cert rsa ca DNS:localhost 2 rsa:2048
    cert ec ca DNS:localhost 2 ec -pkeyopt ec_paramgen_curve:P-256
    cert ip ca IP:127.0.0.1 2 rsa:2048
    cert name ca DNS:example.com 2 rsa:2048
    cert untrusted other DNS:localhost 2 rsa:2048
    cert expired ca DNS:localhost -1 rsa:2048
    """
    subprocess.run(["sh", "-ec", script], cwd=folder, check=True, capture_output=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fetch", action="store_true")
    ap.add_argument("command", nargs="+")
    a = ap.parse_args()
    command = [os.path.abspath(w) if "/" in w and os.path.exists(w) else w for w in a.command]
    failed = 0
    clean = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
    with tempfile.TemporaryDirectory() as t:
        program = os.path.join(t, "main.rana")
        open(program, "w").write(PROGRAM)

        def check(name, want, url, meth="GET", size=0, *given, **env):
            nonlocal failed
            if a.fetch and want.startswith('NetworkError "URL: ') and "host name" not in want:
                want = 'NetworkError "URL: TLS: ...' if "TLS: invalid" in want else 'NetworkError "URL: ...'
            start = time.time()
            r = subprocess.run([*command, "run", program, meth, url, str(size), *given], capture_output=True, text=True,
                               timeout=60, env={**clean, "RANA_HTTP_TIMEOUT_MS": "10000", **env})
            got = (r.stdout + r.stderr).strip().replace(url, "URL")
            good = got.startswith(want[:-3]) if want.endswith("...") else got == want
            if "RANA_HTTP_TIMEOUT_MS" in env and time.time() - start > 5:
                good, got = False, f"{got} after {time.time() - start:.1f} s"
            failed += not good
            print(f"ok   {name}" if good else f"FAIL {name}\n  want {want}\n  got  {got[:300]}")

        def plain(c):
            c.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            return c

        http = f"http://127.0.0.1:{serve()}"
        error = lambda m: f'NetworkError "URL: {m}"'
        closed = error("the connection was closed before the end of the response")
        invalid = error("the response is not valid HTTP")
        check("Content-Length", "200 [content-length=5] hello", http + "/length")
        check("up to the end of the connection", "200 [] hello", http + "/close")
        check("chunked", "200 [transfer-encoding=chunked] hello!", http + "/chunked")
        check("chunked, cut off", closed, http + "/chunk-cut")
        check("chunked, a bad size", invalid, http + "/chunk-bad")
        check("cut off", closed, http + "/cut")
        check("no response", closed, http + "/nothing")
        check("not HTTP", invalid, http + "/garbage")
        if not a.fetch:  # fetch of Node.js 24 refuses it
            check("100 and 103 before the response", "200 [content-length=2] ok", http + "/continue")
        check("204", "204 [a=1]", http + "/no-content")
        b = "b=2, 1" if a.fetch else "b=2 b=1"
        check("the headers: order, case, spaces, Latin-1", f"200 [a=x y {b} c=café content-length=0]", http + "/headers")
        check("HEAD", "200 [content-length=5]", http + "/head", "HEAD")
        check("a long response", f"200 [content-length={LONG}] {LONG}", http + "/long")
        check("a long request", "200 [] got", http + "/post", "POST", LONG)
        check("a response before the request is read", "200 [] got", http + "/early", "POST", LONG)
        check("a header in Latin-1", "200 [] Bytes.of [103 111 116 32 99 97 102 233]", http + "/post", "GET", 0, "café")
        check("the time limit, a response in small parts", 'NetworkError "timeout"', http + "/drip", RANA_HTTP_TIMEOUT_MS="1000")
        check("the time limit, no response", 'NetworkError "timeout"', http + "/silent", RANA_HTTP_TIMEOUT_MS="1000")
        check("a relative redirect", "200 [] the right place", http + "/a/b/relative")
        check("a redirect to another scheme", error("invalid URI scheme ftp"), http + "/other-scheme")
        check("a redirect to a bad URL", 'NetworkError "URL: Illegal character in ...', http + "/bad-location")
        check("302 without Location", "302 [] here", http + "/no-location")
        check("a URL outside ASCII", "200 [] encoded", http + "/あ#x")
        check("an unknown host", error("the host name cannot be resolved"), "http://no-such-host.invalid/")
        check("https to a server without TLS", 'NetworkError "URL: TLS: ...', f"https://localhost:{serve(plain)}/")
        certificates(t)

        def tls(cert, version=None):
            c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            if version == ssl.TLSVersion.TLSv1_1:
                c.set_ciphers("DEFAULT@SECLEVEL=0")
            if version:
                c.minimum_version = c.maximum_version = version
            c.load_cert_chain(f"{t}/{cert}.pem", f"{t}/{cert}.key")
            return f"https://localhost:{serve(lambda s: c.wrap_socket(s, server_side=True))}"

        roots = {"SSL_CERT_FILE": t + "/ca.pem", "NODE_EXTRA_CA_CERTS": t + "/ca.pem"}
        v = ssl.TLSVersion
        for cert in "rsa", "ec":
            for version in v.TLSv1_2, v.TLSv1_3:
                check(f"{version.name} {cert}", "200 [content-length=5] hello", tls(cert, version) + "/length", **roots)
        good = tls("rsa")
        check("TLS, a long response", f"200 [content-length={LONG}] {LONG}", good + "/long", **roots)
        check("TLS, a long request", "200 [] got", good + "/post", "POST", LONG, **roots)
        check("TLS, a redirect", "200 [] the right place", good + "/a/b/relative", **roots)
        check("TLS, the time limit", 'NetworkError "timeout"', good + "/drip", RANA_HTTP_TIMEOUT_MS="1000", **roots)
        check("TLS, the address as the name", "200 [] hello", tls("ip").replace("localhost", "127.0.0.1") + "/close", **roots)
        refused = 'NetworkError "URL: TLS: invalid peer certificate: '
        check("the roots of the system", refused + "UnknownIssuer...", good + "/close")
        check("another name", refused + "...", tls("name") + "/close", **roots)
        check("another root", refused + "UnknownIssuer...", tls("untrusted") + "/close", **roots)
        check("expired", refused + "...", tls("expired") + "/close", **roots)
        check("TLS 1.1", 'NetworkError "URL: TLS: ...', tls("rsa", v.TLSv1_1) + "/close", **roots)

        # a name that only the proxy knows; or the log of the proxy, where the name is not special
        asked = []
        p = f"127.0.0.1:{proxy(asked)}"
        port = http.rsplit(":", 1)[1]
        there, good_port = f"http://proxied.invalid:{port}/length", good.rsplit(":", 1)[1]

        def through(name, hosts, *args, **env):
            nonlocal failed
            asked.clear()
            check(name, *args, **env)
            if asked != hosts:
                failed += 1
                print(f"FAIL {name}: the hosts asked of the proxy\n  want {hosts}\n  got  {asked}")

        hello = "200 [content-length=5] hello"
        once = [f"proxied.invalid:{port}"]
        through("HTTP_PROXY", once, hello, there, HTTP_PROXY="http://" + p)
        through("http_proxy", once, hello, there, http_proxy="http://" + p, HTTP_PROXY="http://127.0.0.1:1")
        through("HTTPS_PROXY", [f"localhost:{good_port}"], hello, good + "/length", HTTPS_PROXY="http://" + p, **roots)
        through("https_proxy", [f"localhost:{good_port}"], hello, good + "/length", https_proxy="http://" + p, **roots)
        through("HTTPS_PROXY, a long response", [f"localhost:{good_port}"], f"200 [content-length={LONG}] {LONG}", good + "/long",
                HTTPS_PROXY="http://" + p, **roots)
        through("HTTPS_PROXY, a certificate for another name", [f"localhost:{good_port}"],
                'NetworkError "URL: TLS: invalid peer certificate: ...', good + "/length", HTTPS_PROXY="http://" + p)
        through("HTTPS_PROXY is not for http", [], hello, http + "/length", HTTPS_PROXY="http://" + p)
        through("a redirect through a proxy", once * 2 if not a.fetch else asked, "200 [] the right place",
                f"http://proxied.invalid:{port}/a/b/relative", HTTP_PROXY="http://" + p)
        direct = ["*", "127.0.0.1", "example.com, 127.0.0.1", f"127.0.0.1:{port}"]
        if not a.fetch:  # not known to the one of Node.js
            direct += ["127.0.0.0/8", "10.0.0.0/8,127.0.0.1/32"]
        for entry in direct:
            through(f"NO_PROXY={entry.replace(port, 'PORT')}", [], hello, http + "/length", HTTP_PROXY="http://" + p, NO_PROXY=entry)
        for entry in "invalid", ".invalid", "*.invalid", "PROXIED.invalid":
            through(f"NO_PROXY={entry}", [], error("the host name cannot be resolved"), there, HTTP_PROXY="http://" + p, no_proxy=entry)
        for entry in "xied.invalid", "128.0.0.0/2", "proxied.invalid:1", "invalid.example":
            through(f"NO_PROXY={entry} is for others", once, hello, there, HTTP_PROXY="http://" + p, NO_PROXY=entry)
        locked = f"127.0.0.1:{proxy(asked, 'us er:p@ss')}"
        through("a proxy with a password", once, hello, there, HTTP_PROXY=f"http://us%20er:p%40ss@{locked}")
        through("a proxy with a password, none given", once, error("the proxy refused the connection: HTTP 407"), there, HTTP_PROXY="http://" + locked)
        through("a proxy that refuses", once, error("the proxy refused the connection: HTTP 403"), there,
                HTTP_PROXY=f"http://127.0.0.1:{proxy(asked, status='403 Forbidden')}")
        through("a proxy that is not there", [], error("the proxy 127.0.0.1:1: cannot connect"), there, HTTP_PROXY="http://127.0.0.1:1")
        if not a.fetch:
            through("a proxy of another kind", [], error("the proxy of the environment cannot be used: its URL does not start with http://"),
                    there, HTTP_PROXY="socks5://" + p)
            through("a proxy without http://", once, hello, there, HTTP_PROXY=p)
            through("HTTP_PROXY in a CGI program", [], error("the host name cannot be resolved"), there, HTTP_PROXY="http://" + p, REQUEST_METHOD="GET")
    raise SystemExit(failed > 0)


main()
