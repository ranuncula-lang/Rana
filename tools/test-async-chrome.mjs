// The browser build in Chromium (Playwright): run the test programs and the fetch test in a page.
import { createServer } from "node:http";
import { readFileSync, readdirSync } from "node:fs";
import { createRequire } from "node:module";
const require = createRequire(import.meta.url);
const { chromium } = require("playwright");
const root = new URL("..", import.meta.url).pathname;
const dist = root + "rana/js/target/scala-3.10.1/rana-opt/";
const types = { js: "text/javascript", wasm: "application/wasm", html: "text/html", rana: "text/plain", txt: "text/plain" };
// the playground contract (web/rana.js) in a Worker, where the heap cannot be measured: the memory limit falls back
// to the stack depth estimate
const workerSrc = `
import rana from "/rana.js";
const head = "project {\\n  entry: Main.main,\\n},\\n";
const out = [];
const r1 = rana.run(head + "main: Io.println \\"hi\\",");
out.push("run: " + JSON.stringify(r1.events) + " exit " + r1.exitCode);
const r2 = rana.check(head + "main: nothing,");
out.push("check: " + r2.diagnostics.map((d) => d.code + " " + d.from + "-" + d.to).join(" "));
out.push("tokenize: " + rana.tokenize("main: + 1 2,").map((t) => t.kind).join(" "));
const r3 = rana.run(head + "f: \\\\(n Num). + 1 (f (+ n 1)),\\nmain: f 0,", { maxMemoryBytes: 64 * 1024 * 1024 });
out.push("deep recursion with 64MB: exit " + r3.exitCode + " " + r3.diagnostics.map((d) => d.code).join(" "));
out.push("version: " + rana.version + " / " + rana.languageVersion);
postMessage(out.join("\\n"));
`;
const srv = createServer((req, res) => {
  const u = req.url.split("?")[0];
  const data = { "/data.txt": "hello from the server", "/n.txt": "abcd" };
  if (data[u]) return setTimeout(() => res.end(data[u]), 30);
  if (u === "/worker.js") { res.setHeader("content-type", "text/javascript"); return res.end(workerSrc); }
  let path = u === "/" ? null : u === "/rana.js" ? root + "web/rana.js" : u.startsWith("/tests/") ? root + u.slice(1) : dist + u.slice(1);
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
  const code = await rana.run(name, src, (s) => out += s, (s) => err += s, { internal: name === "fetch.rana" });
  return { out, err, code };
}, [name, src]);
let fail = 0;
for (const f of readdirSync(root + "tests/programs").filter((f) => f.endsWith(".rana")).sort()) {
  const b = root + "tests/programs/" + f.replace(/\.rana$/, "");
  const r = await runIn(f, readFileSync(b + ".rana", "utf8"));
  const ok = r.out.trimEnd() === readFileSync(b + ".out", "utf8").trimEnd() && String(r.code) === readFileSync(b + ".exit", "utf8").trim();
  if (!ok) fail = 1;
  console.log(`${ok ? "ok  " : "FAIL"} chrome ${f}`);
}
const r = await runIn("fetch.rana", readFileSync(root + "tests/async/fetch.rana", "utf8").replaceAll("http://127.0.0.1:8765", ""));
console.log(r.out + r.err + `exit ${r.code}`);
const seg = await page.evaluate(async (data) => (await import("/main.js")).graphemeCheck(data),
  readFileSync(process.argv[2] || root + "tests/unicode/GraphemeBreakTest.txt", "utf8"));
console.log(`GraphemeBreakTest (rana.text.Grapheme in WebAssembly): ${seg[0]}/${seg[1]} passed`);
const w = await page.evaluate(() => new Promise((resolve) => {
  const wk = new Worker("/worker.js", { type: "module" });
  wk.onmessage = (e) => resolve(e.data);
  wk.onerror = (e) => resolve("worker error: " + e.message);
}));
console.log("contract in a Worker:\n" + w);
await browser.close(); srv.close();
process.exitCode = fail;
