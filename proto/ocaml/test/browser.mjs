// The browser version beyond browser/test: the texts of traps (test/traps), and in real browsers, on the main thread and in
// a Worker, the same results as on Node.js. usage: node browser.mjs DIR [Chrome=COMMAND] [Firefox=COMMAND]
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [dir, ...browsers] = process.argv.slice(2);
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
const sources = [...at(cases, ".rana"), ...at(traps, ".rana")]
  .map((f) => [f.slice(root.length), text(f)])
  .filter(([, s]) => !/Random\.|Io\.(now|monotonic|random)/.test(s));
sources.push(["nested too deeply", "x: " + "(".repeat(20000) + "1" + ")".repeat(20000) + ","], ["after that", "project { entry: Main.main, },\nmain: 1,"]);
const page = (where) => `
${where === "Worker" ? "" : `new Worker("/worker.js", { type: "module" });`}
const calls = ${calls};
try {
  const { default: rana, __testing } = await import("/rana.js");
  for (const f of ${JSON.stringify(modules.map((_, i) => `/module/${i}`))}) {
    const r = await fetch(f);
    __testing.provide(r.headers.get("x-path"), new Uint8Array(await r.arrayBuffer()));
  }
  const results = calls(rana, await (await fetch("/sources")).json());
  const http = await rana.runAsync(\`project { entry: Main.main, },\\nmain: do { t <- Http.get-text "\${location.origin}/hello", Io.println t, },\`);
  await fetch("/done/${where}", { method: "POST", body: JSON.stringify([...results, ["Http.send", JSON.stringify(http)]]) });
} catch (e) {
  await fetch("/done/${where}", { method: "POST", body: JSON.stringify([["the page", String(e) + e.stack]]) });
}`;

const args = {
  Chrome: (work, url) => ["--headless", "--no-sandbox", "--disable-gpu", `--user-data-dir=${work}`, url],
  Firefox: (work, url) => {
    // nothing of its own: no first page, no updates, no reports
    const off = ["app.update.enabled", "app.normandy.enabled", "browser.shell.checkDefaultBrowser", "datareporting.policy.dataSubmissionEnabled",
      "extensions.update.enabled", "toolkit.telemetry.enabled", "network.captive-portal-service.enabled", "network.connectivity-service.enabled"];
    writeFileSync(join(work, "user.js"), off.map((k) => `user_pref("${k}", false);\n`).join("") + `user_pref("browser.startup.homepage_override.mstone", "ignore");\n`);
    return ["--headless", "--no-remote", "--profile", work, url];
  },
};

// why a module is not valid is said by the engine, in its words
const plain = (r) => r?.replace(/(cannot load the module file `[^`]*` as wasm: )(?:[^"\\]|\\.)+/g, "$1...");

// what the page gives in a browser, by where it ran
async function open(name, command) {
  const got = {};
  const work = mkdtempSync(join(tmpdir(), "rana-"));
  await new Promise((finished) => {
    let browser;
    // the command may be a script that starts the browser
    const end = () => { try { process.kill(-browser.pid, "SIGKILL"); } catch {} };
    const late = setTimeout(() => { report(name, false, "no results in 150 s"); end(); }, 150_000);
    const server = createServer(async (req, res) => {
      const send = (type, body, extra = {}) => res.writeHead(200, { "content-type": type, ...extra }).end(body);
      const u = decodeURIComponent(req.url);
      if (u === "/") send("text/html", `<!doctype html><script type="module">${page("main thread")}</script>`);
      else if (u === "/worker.js") send("text/javascript", page("Worker"));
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
        if (Object.keys(got).length === 2) end();
      } else if (/^\/(rana|rana_web|code-\w+)\.(js|wasm)$/.test(u)) send(u.endsWith("js") ? "text/javascript" : "application/wasm", readFileSync(join(dir, u)));
      else res.writeHead(404).end();
    });
    server.listen(0, "127.0.0.1", () => {
      const ended = () => { clearTimeout(late); server.close(); server.closeAllConnections(); finished(); };
      browser = spawn(command, args[name](work, `http://127.0.0.1:${server.address().port}/`), { stdio: "ignore", detached: true });
      browser.on("error", (e) => { report(name, false, e); ended(); });
      browser.on("close", ended);
    });
  });
  rmSync(work, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 });
  return got;
}

const here = browsers.length ? calls(rana, sources) : [];
here.push(["Http.send", JSON.stringify({ events: [{ stream: "out", text: "hello\n" }], exitCode: 0, value: null, diagnostics: [] })]);
for (const b of browsers) {
  const [name, command] = b.split("=");
  const got = await open(name, command);
  for (const where of ["main thread", "Worker"]) {
    const there = new Map(got[where] ?? []);
    const other = here.filter(([source, r]) => plain(there.get(source)) !== plain(r));
    report(`${name}, ${where}: ${here.length} sources as on Node.js`, other.length === 0,
      [there.get("the page") ?? "", ...other.slice(0, 20).map(([source, r]) => `${source}\n  Node.js ${r.slice(0, 300)}\n  ${name} ${there.get(source)?.slice(0, 300)}`)].join("\n"));
  }
}
process.exitCode = failures ? 1 : 0;
