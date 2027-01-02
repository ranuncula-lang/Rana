// The browser version gives the same as another one (the Scala version): run, runAsync, check, test and tokenize of every
// source in tests/ and examples/, each result with every field.
// usage: node browser_compare.mjs REFERENCE_DIR DIR [PART/PARTS]
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const root = new URL("../../..", import.meta.url).pathname;
const [part, parts] = (process.argv[4] ?? "1/1").split("/").map(Number);
const [reference, mine] = await Promise.all(
  process.argv.slice(2, 4).map(async (d) => {
    const m = await import(pathToFileURL(resolve(d, "rana.js")).href);
    for (const f of readdirSync(join(root, "tests/cases/wasm_modules")))
      m.__testing.provide(`./wasm_modules/${f}`, new Uint8Array(readFileSync(join(root, "tests/cases/wasm_modules", f))));
    return m.default;
  }),
);

const sources = ["tests", "examples"]
  .flatMap((d) => readdirSync(join(root, d), { recursive: true }).map((f) => `${d}/${f}`))
  // the Scala version takes a minute for each run of v26_a8_pow_guaranteed.rana in the browser
  .filter((f) => f.endsWith(".rana") && !/^tests\/((http|async|serve)\/|cases\/v26_a8_pow_guaranteed)/.test(f))
  .sort()
  .map((f) => [f, readFileSync(join(root, f), "utf8")]);
const tokens = readFileSync(join(root, "tests/tokenize_cases.txt"), "utf8").split("\n");
tokens.forEach((l, i) => l.startsWith("== ") && sources.push([`tokenize ${l}`, tokens[i + 1].replaceAll("<BOM>", "\uFEFF")]));
// positions after characters that are two units of UTF-16, and sources with unpaired surrogates
sources.push(["a position after emoji", 'x: "😀😀", y: nothing, ; 😀\n'], ["a surrogate", "x: 1, ; \uDC00"], ["a surrogate after a pair", "; 😀\uD800"]);

let passed = 0, total = 0;
const same = (name, a, b) => {
  const [x, y] = [a, b].map((v) => JSON.stringify(v));
  total++;
  if (x === y) return passed++;
  let i = 0;
  while (x[i] === y[i]) i++;
  const from = Math.max(0, i - 60);
  console.log(`FAIL browser ${name}\n  reference ${x.slice(from, i + 200)}\n  this      ${y.slice(from, i + 200)}`);
};
// an exception is a result too
const attempt = async (f) => {
  try { return await f(); } catch (e) { return { thrown: String(e) }; }
};
const both = async (name, f) => same(name, await attempt(() => f(reference)), await attempt(() => f(mine)));

for (const [i, [name, source]] of sources.entries()) {
  if (i % parts !== part - 1) continue;
  const given = (k) => source.split("\n").filter((l) => l.startsWith(`;; ${k}: `)).map((l) => l.slice(k.length + 5));
  const options = { stdin: given("stdin").map((l) => l + "\n").join(""), args: given("args").flatMap((l) => l.split(" ")) };
  await both(`tokenize ${name}`, (r) => r.tokenize(source));
  await both(`check ${name}`, (r) => r.check(source));
  await both(`test ${name}`, (r) => r.test(source));
  await both(`run ${name}`, (r) => r.run(source, options));
  await both(`runAsync ${name}`, (r) => r.runAsync(source, options));
}

if (part === parts) {
  // Http.send, against the server of tools/test-http.sh
  const work = mkdtempSync(join(tmpdir(), "rana-"));
  const key = join(work, "key.pem"), cert = join(work, "cert.pem");
  execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=127.0.0.1", "-days", "1", "-keyout", key, "-out", cert], { stdio: "ignore" });
  const server = spawn("node", [join(root, "tests/http/server.mjs"), "18788", key, cert], { stdio: "ignore" });
  const origin = "http://127.0.0.1:18788";
  try {
    for (let i = 0; i < 100 && !(await fetch(origin + "/data.txt").catch(() => null)); i++) await new Promise((r) => setTimeout(r, 100));
    const client = readFileSync(join(root, "tests/http/client.rana"), "utf8");
    await both("run with Http.send", (r) => r.run(client));
    const main = (body) => `project { entry: Main.main, },\norigin: "${origin}",\nmain: do {\n${body}\n},\n`;
    const caught = (path) => `  a <- Fail.to-result (Http.get-text (cat origin "${path}")), Io.println (inspect a),`;
    for (const p of ["/data.txt", "/status/404", "/redirect/3", "/redirect/21"]) await both(`runAsync ${p}`, (r) => r.runAsync(main(caught(p))));
    await both("runAsync, nothing listens", (r) => r.runAsync(main(caught("/data.txt")).replace("18788", "9")));
    await both("runAsync, a failure after a response", (r) => r.runAsync(main(caught("/data.txt") + "\n  Fail.fail (IoError \"gone\"),")));
    // runs that wait at the same time, each with its own output, input, arguments and types
    const waiting = (n) =>
      `type T${n}: | A${n} | B${n} Num derive = inspect,\n` +
      main(`  x <- Io.read-line, a <- Io.args, t <- Http.get-text (cat origin "/slow?ms=${300 - 100 * n}"), y <- Io.read-line, Io.println (inspect [(inspect x) t (inspect y) (inspect a) (inspect (B${n} ${n}))]),`);
    await both("runAsync, three at once", (r) => Promise.all([0, 1, 2].map((n) => r.runAsync(waiting(n), { stdin: `a${n}\nb${n}\n`, args: [`c${n}`] }))));
    const deep = "x: " + "(".repeat(20000) + "1" + ")".repeat(20000) + ",";
    await both("check of what is too deep while another run waits", (r) => {
      const run = r.runAsync(waiting(0), { stdin: "a\nb\n" });
      const check = r.check(deep);
      return run.then((x) => [x, check]);
    });
  } finally {
    server.kill();
    rmSync(work, { recursive: true });
  }
}
console.log(`${passed}/${total} passed`);
process.exit(passed === total ? 0 : 1);
