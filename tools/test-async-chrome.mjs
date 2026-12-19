// The browser build in Chromium (Playwright): run the test programs and the fetch test in a page.
import { createServer } from "node:http";
import { readFileSync, readdirSync } from "node:fs";
import { createRequire } from "node:module";
const require = createRequire(import.meta.url);
const { chromium } = require("playwright");
const root = new URL("..", import.meta.url).pathname;
const dist = root + "rana/js/target/scala-3.10.1/rana-opt/";
const types = { js: "text/javascript", wasm: "application/wasm", html: "text/html", rncl: "text/plain", txt: "text/plain" };
const srv = createServer((req, res) => {
  const u = req.url.split("?")[0];
  const data = { "/data.txt": "hello from the server", "/n.txt": "abcd" };
  if (data[u]) return setTimeout(() => res.end(data[u]), 30);
  let path = u === "/" ? null : u.startsWith("/tests/") ? root + u.slice(1) : dist + u.slice(1);
  if (u === "/") { res.setHeader("content-type", "text/html"); return res.end("<!doctype html><title>rana</title>"); }
  try { const b = readFileSync(path); res.setHeader("content-type", types[u.split(".").pop()] || "application/octet-stream"); res.end(b); }
  catch { res.statusCode = 404; res.end("no"); }
}).listen(8765, "127.0.0.1");
const browser = await chromium.launch();
const page = await browser.newPage();
await page.goto("http://127.0.0.1:8765/");
console.log("browser:", browser.version());
const runIn = (name, src) => page.evaluate(async ([name, src]) => {
  const rana = await import("/main.js");
  let out = "", err = "";
  const code = await rana.run(name, src, (s) => out += s, (s) => err += s, { internal: name === "fetch.rncl" });
  return { out, err, code };
}, [name, src]);
let fail = 0;
for (const f of readdirSync(root + "tests/programs").filter((f) => f.endsWith(".rncl")).sort()) {
  const b = root + "tests/programs/" + f.replace(/\.rncl$/, "");
  const r = await runIn(f, readFileSync(b + ".rncl", "utf8"));
  const ok = r.out.trimEnd() === readFileSync(b + ".out", "utf8").trimEnd() && String(r.code) === readFileSync(b + ".exit", "utf8").trim();
  if (!ok) fail = 1;
  console.log(`${ok ? "ok  " : "FAIL"} chrome ${f}`);
}
const r = await runIn("fetch.rncl", readFileSync(root + "tests/async/fetch.rncl", "utf8").replaceAll("http://127.0.0.1:8765", ""));
console.log(r.out + r.err + `exit ${r.code}`);
const seg = await page.evaluate(async (data) => (await import("/main.js")).graphemeCheck(data),
  readFileSync(process.argv[2] || root + "tests/unicode/GraphemeBreakTest.txt", "utf8"));
console.log(`GraphemeBreakTest (rana.text.Grapheme in WebAssembly): ${seg[0]}/${seg[1]} passed`);
await browser.close(); srv.close();
process.exitCode = fail;
