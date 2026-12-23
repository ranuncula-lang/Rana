// Uses the files for pages in a Worker of Chromium, as the playground does.
// usage: node test-worker.cjs DIST
const fs = require("fs"), http = require("http"), path = require("path");
const { chromium } = require("playwright");
const dist = path.resolve(process.argv[2]);

const worker = `
import rana from "/rana.js";
const program = (body) => "project { entry: Main.main, },\\n" + body;
const results = [];
const check = (name, isOk, got) => results.push([name, isOk, JSON.stringify(got)]);
let r = rana.run(program('main: Io.println "hi",'));
check("run", r.exitCode === 0 && r.events[0].text === "hi\\n", r);
r = rana.check(program("main: nothing,"));
check("check", r.diagnostics[0].code === "E0447" && r.diagnostics[0].to - r.diagnostics[0].from === 7, r);
r = rana.test('t: Test.eq "a" 1 1,');
check("test", r.exitCode === 0 && r.results[0].pass, r);
r = rana.tokenize("main: + 1 2,").map((t) => t.kind).join(" ");
check("tokenize", r === "identifier symbol identifier number number symbol", r);
r = rana.run(program("f: \\\\(n Num). + 1 (f (+ n 1)),\\nmain: f 0,"), { maxMemoryBytes: 64 * 1024 * 1024 });
check("recursion without end", r.exitCode === 3 && r.diagnostics[0].code === "R0016", r);
r = rana.check(program("main: " + "(".repeat(100000)));
check("deep nesting", r.diagnostics[0].code === "E0601", r);
r = rana.run(program('f: Text -> Bool\\nf: Regex.matches? (Regex.of-text "a+"),\\nmain: 1,'));
check("the instance after an error", rana.run(program("main: 1,")).value === "1", r);
r = await Promise.all([1, 2, 3].map((n) => rana.runAsync(program("main: do {\\n  a <- Io.now,\\n  Io.println (inspect (> a " + n + ")),\\n},"))));
check("runs side by side", r.every((x) => x.events[0].text === "True\\n"), r);
postMessage(results);
`;

const types = { ".js": "text/javascript", ".wasm": "application/wasm" };
const server = http.createServer((request, response) => {
  const file = path.join(dist, request.url);
  const give = (type, body) => response.writeHead(200, { "content-type": type }).end(body);
  if (request.url === "/") return give("text/html", "<!doctype html><title>rana</title>");
  if (request.url === "/worker.js") return give("text/javascript", worker);
  if (!fs.existsSync(file)) return response.writeHead(404).end();
  give(types[path.extname(file)] ?? "text/plain", fs.readFileSync(file));
});
server.listen(0, "127.0.0.1", async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  await page.goto(`http://127.0.0.1:${server.address().port}/`);
  const results = await page.evaluate(() => new Promise((resolve) => {
    const worker = new Worker("/worker.js", { type: "module" });
    worker.onmessage = (e) => resolve(e.data);
    worker.onerror = (e) => resolve([["load", false, e.message]]);
  }));
  for (const [name, isOk, got] of results) if (!isOk) console.log(`FAIL ${name}: ${got}`);
  console.log(`worker (Chromium ${browser.version()}): ${results.filter((r) => r[1]).length}/${results.length} passed`);
  process.exitCode = results.every((r) => r[1]) ? 0 : 1;
  await browser.close();
  server.close();
});
