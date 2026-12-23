// Run programs from their sources with rana_machine.wasm in Chromium (for hosts.py).
// usage: node browser_cases.cjs WASM   (standard input: a JSON list of programs; texts are in Base64)
const fs = require("fs"), http = require("http"), path = require("path");
const { chromium } = require("playwright");
const web = (name) => path.join(__dirname, "../wasm", name);
const files = {
  "/": ["text/html", web("index.html")],
  "/host.js": ["text/javascript", web("host.js")],
  "/rana_machine.wasm": ["application/wasm", process.argv[2]],
};
const jobs = JSON.parse(fs.readFileSync(0, "utf8"));
const server = http.createServer((q, r) => {
  const f = files[q.url];
  if (!f) return r.writeHead(404).end();
  r.writeHead(200, { "content-type": f[0] }).end(fs.readFileSync(f[1]));
});
server.listen(0, "127.0.0.1", async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  await page.goto(`http://127.0.0.1:${server.address().port}/`);
  const results = await page.evaluate(async (jobs) => {
    const { module } = await window.load();
    const bytes = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
    return jobs.map((job) => {
      try {
        const r = window.runSources(module, { ...job, stdin: bytes(job.stdin), files: job.files.map((f) => f.map(bytes)),
          modules: job.modules.map(([path, b]) => [path, bytes(b)]) });
        return [r.text, r.warnings];
      } catch (e) {
        return ["trap", String(e)];
      }
    });
  }, jobs);
  console.log(JSON.stringify(results));
  await browser.close();
  server.close();
});
