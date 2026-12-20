// The server for tools/test-http.sh: HTTP on PORT and HTTPS (a self-signed certificate, which Rana must refuse) on
// PORT+1. usage: node server.mjs PORT KEY CERT
import { createServer } from "node:http";
import { createServer as createTls } from "node:https";
import { readFileSync } from "node:fs";

const [port, key, cert] = [Number(process.argv[2]), process.argv[3], process.argv[4]];
function handle(req, res) {
  const u = new URL(req.url, "http://localhost");
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const body = Buffer.concat(chunks);
    const p = u.pathname;
    let m;
    if (p === "/data.txt") res.end("data from the server\n");
    else if ((m = p.match(/^\/status\/(\d+)$/))) { res.statusCode = Number(m[1]); res.end(`status ${m[1]}\n`); }
    else if ((m = p.match(/^\/redirect\/(\d+)$/))) {
      const n = Number(m[1]);
      res.statusCode = 302;
      res.setHeader("Location", n > 1 ? `/redirect/${n - 1}` : "/data.txt");
      res.end();
    } else if (p === "/see-other") { res.statusCode = 303; res.setHeader("Location", "/echo"); res.end(); }
    else if (p === "/temporary") { res.statusCode = 307; res.setHeader("Location", "/echo"); res.end(); }
    else if (p === "/echo") {
      res.setHeader("X-Test", "yes");
      res.end(`${req.method} ${req.url} x-a=${req.headers["x-a"] ?? "-"} body=${body.toString("utf8")}\n`);
    } else if (p === "/bad-utf8") res.end(Buffer.from([0x61, 0xff, 0x62]));
    else if (p === "/slow") setTimeout(() => res.end("slow\n"), Number(u.searchParams.get("ms") ?? 3000));
    else { res.statusCode = 404; res.end("not found\n"); }
  });
}
createServer(handle).listen(port, "127.0.0.1");
createTls({ key: readFileSync(key), cert: readFileSync(cert) }, handle).listen(port + 1, "127.0.0.1");
