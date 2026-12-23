// Run rana_machine.wasm in Chromium through wasm/index.html and print the results as JSON.
// usage: node browser.cjs WASM REPEAT   (standard input: a JSON list of [program, n, check])
// Each repetition starts a new browser, so no run profits from code compiled earlier.
const fs = require("fs"), http = require("http"), path = require("path");
const { chromium } = require("playwright");
const [wasm, repeat] = [process.argv[2], Number(process.argv[3])];
const jobs = JSON.parse(fs.readFileSync(0, "utf8"));
const files = {
  "/": ["text/html", path.join(__dirname, "../wasm/index.html")],
  "/host.js": ["text/javascript", path.join(__dirname, "../wasm/host.js")],
  "/rana_machine.wasm": ["application/wasm", wasm],
};
const server = http.createServer((q, r) => {
  const f = files[q.url];
  if (!f) return r.writeHead(404).end();
  r.writeHead(200, { "content-type": f[0] }).end(fs.readFileSync(f[1]));
});
server.listen(0, "127.0.0.1", async () => {
  const result = { runs: jobs.map(() => []), compileMs: [], sha256: null, version: null };
  for (let i = 0; i < repeat; i++) {
    const browser = await chromium.launch();
    result.version = browser.version();
    for (const [k, job] of jobs.entries()) {
      const page = await browser.newPage();
      await page.goto(`http://127.0.0.1:${server.address().port}/`);
      const [loaded, run] = await page.evaluate(async ([letter, n, check]) => {
        const l = await window.load();
        return [{ compileMs: l.compileMs, sha256: l.sha256 }, await window.run(l.module, letter, n, check)];
      }, job);
      result.sha256 = loaded.sha256;
      result.compileMs.push(loaded.compileMs);
      result.runs[k].push(run);
      await page.close();
    }
    await browser.close();
  }
  console.log(JSON.stringify(result));
  server.close();
});
