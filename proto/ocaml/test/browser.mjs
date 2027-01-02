// The browser version beyond browser/test: the texts of traps (test/traps), and in Chrome, on the main thread and in a
// Worker, the same results as on Node.js. usage: node browser.mjs DIR [CHROME]
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [dir, chrome] = process.argv.slice(2);
const root = new URL("../../..", import.meta.url).pathname;
const traps = new URL("traps", import.meta.url).pathname;
const cases = join(root, "tests/cases");
const at = (folder, end) => readdirSync(folder).filter((f) => f.endsWith(end)).sort().map((f) => join(folder, f));
const modules = [cases, traps].flatMap((d) => at(join(d, "wasm_modules"), ".wasm"));
const text = (f) => readFileSync(f, "utf8");

let failures = 0;
const report = (name, ok, shown) => {
  failures += !ok;
  console.log(ok ? `ok   ${name}` : `FAIL ${name}: ${shown}`);
};

const { default: rana, __testing } = await import(pathToFileURL(resolve(dir, "rana.js")).href);
for (const f of modules) __testing.provide(`./wasm_modules/${f.split("/").pop()}`, new Uint8Array(readFileSync(f)));
for (const f of at(traps, ".rana")) {
  const want = text(f).split("\n")[0].slice(";; expect: ".length);
  const got = rana.run(text(f)).diagnostics.map((d) => d.message).join("\n");
  report(`trap ${f.split("/").pop()}`, want.endsWith("...") ? got.startsWith(want.slice(0, -3)) : got === want, got);
}

// every case, and what is too deep for the stack; runs in the page too. Not what takes long, or differs from time to time
const calls = (rana, sources) =>
  sources.map(([name, s]) => [name, JSON.stringify([rana.run(s), rana.check(s), rana.test(s), rana.tokenize(s)])]);
if (chrome) {
  const sources = [...at(cases, ".rana"), ...at(traps, ".rana")]
    .map((f) => [f.slice(root.length), text(f)])
    .filter(([, s]) => !/Random\.|Io\.(now|monotonic|random)/.test(s));
  sources.push(["nested too deeply", "x: " + "(".repeat(20000) + "1" + ")".repeat(20000) + ","], ["after that", "project { entry: Main.main, },\nmain: 1,"]);
  const page = (worker) => `${worker ? "" : `new Worker("/worker.js", { type: "module" });`}
    import rana, { __testing } from "/rana.js";
    const calls = ${calls};
    for (const f of ${JSON.stringify(modules.map((_, i) => `/module/${i}`))}) {
      const r = await fetch(f);
      __testing.provide(r.headers.get("x-path"), new Uint8Array(await r.arrayBuffer()));
    }
    const results = calls(rana, await (await fetch("/sources")).json());
    const http = await rana.runAsync(\`project { entry: Main.main, },\\nmain: do { t <- Http.get-text "\${location.origin}/hello", Io.println t, },\`);
    await fetch("/done/${worker ? "Worker" : "main thread"}", { method: "POST", body: JSON.stringify([...results, ["Http.send", JSON.stringify(http)]]) });`;
  const got = {};
  const work = mkdtempSync(join(tmpdir(), "rana-"));
  await new Promise((finished) => {
    let browser;
    const late = setTimeout(() => { report("Chrome", false, "no results in 100 s"); browser.kill(); }, 100_000);
    const server = createServer(async (req, res) => {
      const send = (type, body, extra = {}) => res.writeHead(200, { "content-type": type, ...extra }).end(body);
      const u = decodeURIComponent(req.url);
      if (u === "/") send("text/html", `<!doctype html><script type="module">${page(false)}</script>`);
      else if (u === "/worker.js") send("text/javascript", page(true));
      else if (u === "/sources") send("application/json", JSON.stringify(sources));
      else if (u === "/hello") send("text/plain", "hello");
      else if (u.startsWith("/module/")) {
        const f = modules[u.slice(8)];
        send("application/wasm", readFileSync(f), { "x-path": `./wasm_modules/${f.split("/").pop()}` });
      } else if (u.startsWith("/done/")) {
        let body = "";
        for await (const part of req.setEncoding("utf8")) body += part;
        got[u.slice(6)] = JSON.parse(body);
        send("text/plain", "");
        if (Object.keys(got).length === 2) browser.kill();
      } else if (/^\/(rana|rana_web|code-\w+)\.(js|wasm)$/.test(u)) send(u.endsWith("js") ? "text/javascript" : "application/wasm", readFileSync(join(dir, u)));
      else res.writeHead(404).end();
    });
    server.listen(0, "127.0.0.1", () => {
      const args = ["--headless", "--no-sandbox", "--disable-gpu", `--user-data-dir=${work}`, `http://127.0.0.1:${server.address().port}/`];
      browser = spawn(chrome, args, { stdio: "ignore" });
      browser.on("error", (e) => report("Chrome", false, e));
      browser.on("close", () => { clearTimeout(late); server.close(); server.closeAllConnections(); finished(); });
    });
  });
  rmSync(work, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  const here = calls(rana, sources);
  here.push(["Http.send", JSON.stringify({ events: [{ stream: "out", text: "hello\n" }], exitCode: 0, value: null, diagnostics: [] })]);
  for (const where of ["main thread", "Worker"]) {
    const there = got[where] ?? [];
    const other = here.filter(([, r], i) => there[i]?.[1] !== r);
    report(`Chrome, ${where}: ${here.length} sources as on Node.js`, other.length === 0,
      other.slice(0, 20).map(([name, r]) => `${name}\n  Node.js ${r.slice(0, 300)}\n  Chrome  ${there.find((x) => x[0] === name)?.[1].slice(0, 300)}`).join("\n"));
  }
}
process.exitCode = failures ? 1 : 0;
