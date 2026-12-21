// Run the browser version (the output of build.sh) on Node.js against the tests in tests/cases.
//   node browser/test/run_tests.mjs <build.sh output directory> <tests/cases>
// Directive lines are read as in tests/run_tests.ml. Codes in ;; error: and ;; warning: (E0402 etc.) are compared with the diagnostic's code.
// Tests that have no meaning in the browser version are excluded, or get a different expected result,
// in the table in browser/test/browser_cases.mjs.
import { readFileSync, readdirSync, statSync, existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { overrides } from "./browser_cases.mjs";
import { fillVersion } from "./version.mjs";

const [dist, casesDir] = process.argv.slice(2).map((p) => resolve(p));
const { default: rana, __testing } = await import(pathToFileURL(join(dist, "rana.js")).href);

// Provide the #extern modules (wasm_modules) instead of files
const mods = join(casesDir, "wasm_modules");
for (const f of readdirSync(mods)) __testing.provide(`./wasm_modules/${f}`, new Uint8Array(readFileSync(join(mods, f))));

// Folders that hold only main.rana (such as the #project spec tests) are run as single-source tests
const dirs = readdirSync(casesDir).filter((f) => existsSync(join(casesDir, f, "main.rana"))).sort();
const single = dirs.filter((d) => readdirSync(join(casesDir, d)).length === 1);
const files = readdirSync(casesDir).filter((f) => f.endsWith(".rana")).concat(single.map((d) => `${d}/main.rana`)).sort();

let passed = 0, failed = 0, skipped = [];
for (const d of dirs) if (!single.includes(d)) skipped.push([d, "project (multi-source) test; the browser version receives only one source"]);

const strip = (l) => (l.startsWith(";;; ") ? l.slice(1) : l);
for (const f of files) {
  const ov = overrides[f] ?? {};
  if (ov.skip) { skipped.push([f, ov.skip]); continue; }
  // source: a function that rewrites the source (turns tests of invalid UTF-8 bytes into tests of unpaired surrogates)
  const raw = fillVersion(readFileSync(join(casesDir, f), "utf8"));
  const text = ov.source ? ov.source(raw) : raw;
  // Leading BOMs (any number) are removed only when reading the directives (for the N45 tests)
  const rawLines = text.replace(/^\uFEFF+/, "").split("\n");
  const lines = rawLines.map(strip);
  const first = lines.find((l) => l.startsWith(";; expect: ") || l.startsWith(";; error: ")) ?? lines[0];
  const pick = (p) => lines.filter((l) => l.startsWith(p)).map((l) => l.slice(p.length));
  const stdin = pick(";; stdin: ");
  const isTest = lines.includes(";; mode: test");
  // ;; mode: check (since 0.4): check of rana.js returns only diagnostics (no `Name: Type` lines), so these tests check that
  // there is no error (or the expected error) and the expected warnings
  const isCheck = lines.includes(";; mode: check");
  let outs = ov.out ?? pick(";; out: ");
  let expect = ov.expect ?? (first.startsWith(";; expect: ") ? first.slice(11) : null);
  let error = ov.error ?? (first.startsWith(";; error: ") ? first.slice(10) : null);
  // If the native expectation is "file:line:col: description", check the position as errorAt and compare only the description
  let autoAt = null;
  if (!ov.error && error !== null) {
    const m = error.match(/^([^:\s]+\.rana):(\d+):(\d+): (.*)$/s);
    if (m && m[1] === f) { autoAt = [Number(m[2]), Number(m[3])]; error = m[4]; }
  }
  if (ov.out || ov.expect || ov.error) { if (!ov.out) outs = []; if (!ov.expect) expect = null; if (!ov.error) error = null; }
  const wantWarn = ov.warnings ?? pick(";; warning: ");
  const noWarn = lines.includes(";; no-warning");
  const isCode = (w) => /^[EWR]\d{4}$/.test(w);

  let result, warns;
  if (isCheck) {
    const r = rana.check(text);
    warns = r.diagnostics.filter((d) => d.severity === "warning");
    const errs = r.diagnostics.filter((d) => d.severity === "error");
    if (errs.length) result = { err: errs[0].message, code: errs[0].code, from: errs[0].from };
    else { result = { ok: "" }; if (error === null) { outs = []; expect = ""; } }
  } else if (isTest) {
    const r = rana.test(text);
    warns = r.diagnostics.filter((d) => d.severity === "warning");
    const errs = r.diagnostics.filter((d) => d.severity === "error");
    if (errs.length) result = { err: errs[0].message, code: errs[0].code };
    else {
      const ls = r.results.map((t) => (t.pass ? `ok   ${t.name}` : t.message === "" ? `FAIL ${t.name}` : `FAIL ${t.name}: ${t.message}`));
      const n = r.results.length, k = r.results.filter((t) => t.pass).length;
      ls.push(`;; tests: ${n}, passed: ${k}`);
      result = { ok: ls.join("\n") };
    }
  } else {
    const r = rana.run(text, { stdin: ov.stdin ?? (stdin.length ? stdin.join("\n") + "\n" : ""), args: ov.args ?? [], maxMemoryBytes: ov.maxMemoryBytes ?? 256 * 1024 * 1024 });
    warns = r.diagnostics.filter((d) => d.severity === "warning");
    const errs = r.diagnostics.filter((d) => d.severity === "error");
    let io = r.events.map((e) => (e.stream === "err" ? "[stderr] " + e.text : e.text)).join("");
    if (io.endsWith("\n")) io = io.slice(0, -1);
    if (errs.length) result = { err: errs[0].message, code: errs[0].code, from: errs[0].from };
    else if (r.value !== null) result = { ok: r.value };
    else result = { ok: r.exitCode !== 0 ? (io === "" ? "" : io + "\n") + `[exit ${r.exitCode}]` : io };
  }
  const show = (r) => (r.err !== undefined ? "error " + r.err : "output " + r.ok);
  let ok, msg;
  // Compare with code if it is a code, otherwise check whether message contains it
  const missing = wantWarn.filter((w) => !warns.some((x) => (isCode(w) ? x.code === w : x.message.includes(w))));
  const warnText = warns.map((x) => x.message).join(" / ");
  if (noWarn && warns.length) [ok, msg] = [false, "expected no warnings, got: " + warnText];
  else if (missing.length) [ok, msg] = [false, `missing warnings ${missing.join(", ")} (got: ${warnText})`];
  else if (outs.length) [ok, msg] = [result.ok === outs.join("\n"), `expected\n${outs.join("\n")}\nactual\n${show(result)}`];
  else if (expect !== null) [ok, msg] = [result.ok === expect, `expected ${expect} / actual ${show(result)}`];
  else if (error !== null)
    [ok, msg] = [result.err !== undefined && (isCode(error) ? result.code === error : result.err.includes(error)), `expected error ${error} / actual ${show(result)}`];
  else [ok, msg] = [false, "the first line has no ;; expect: or ;; error: (or ;; out: lines)"];
  // errorAt: [line, column] (columns count code points, as the native version shows them). Compare with the diagnostic's from (UTF-16)
  const errorAt = ov.errorAt ?? autoAt;
  if (ok && errorAt) {
    const [ln, col] = errorAt;
    const lineStart = text.split("\n").slice(0, ln - 1).reduce((a, l) => a + l.length + 1, 0);
    const want = lineStart + [...text.slice(lineStart)].slice(0, col - 1).join("").length;
    if (result.from !== want) [ok, msg] = [false, `error position from ${result.from} / expected ${want} (${ln}:${col})`];
  }
  if (ok) { passed++; console.log(`ok   ${f}${ov.out || ov.expect || ov.error ? " (browser expectation)" : ""}`); }
  else { failed++; console.log(`FAIL ${f}\n     ${msg}`); }
}
for (const [f, why] of skipped) console.log(`skip ${f}: ${why}`);
console.log(`${passed}/${passed + failed} passed (${skipped.length} skipped)`);
process.exit(failed ? 1 : 0);
