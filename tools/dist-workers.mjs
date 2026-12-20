// Lay out the runtime of a Cloudflare Worker for `rana bundle --target workers` (default target/workers-runtime;
// the release bundle has it in lib/workers):
//   rana.wasm       the body of Rana (the browser build's, after wasm-opt), a module the host compiles
//   regex.wasm      the standard regex extension (stdext/regex.wasm), the same
//   rana_worker.js  the Scala.js output with its loader, which instantiates the compiled body; the js-string
//                   builtins cannot be asked of a module the host compiled, so they are given as JS functions
//   host.mjs        web/worker-host.mjs
// usage: node tools/dist-workers.mjs [OUT_DIR]. Run `sbt ranaJS/fullLinkJS` and tools/dist-browser.sh first.
import { readFileSync, writeFileSync, mkdirSync, readdirSync, copyFileSync, existsSync, rmSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const out = process.argv[2] ?? join(root, "target/workers-runtime");
const opt = join(root, "rana/js/target/scala-3.10.1/rana-opt");
const distDir = [join(root, "target/browser-dist"), join(root, "dist/browser")].find((d) => existsSync(d));
const fail = (m) => { console.error("dist-workers.mjs: " + m); process.exit(1); };
if (!distDir) fail("no browser build (run tools/dist-browser.sh)");
const body = readdirSync(distDir).find((f) => /^code-.*\.wasm$/.test(f));
if (!body) fail(`no code-*.wasm in ${distDir}`);
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
copyFileSync(join(distDir, body), join(out, "rana.wasm"));
copyFileSync(join(root, "stdext/regex.wasm"), join(out, "regex.wasm"));
copyFileSync(join(root, "web/worker-host.mjs"), join(out, "host.mjs"));

// each pattern must occur exactly once: stop when the generated code changes shape
function once(text, pat, what) {
  const n = text.split(pat).length - 1;
  if (n !== 1) fail(`${what}: ${n} occurrences of ${JSON.stringify(pat)} (expected 1)`);
}
let loader = readFileSync(join(opt, "__loader.js"), "utf8");
const optsAt = "  const options = {";
once(loader, optsAt, "__loader.js");
once(loader, "export async function load(", "__loader.js");
loader = loader.replace("export async function load(", "async function __load(").replace(optsAt, `  if (wasmFileURL instanceof WebAssembly.Module) {
    importsObj["wasm:js-string"] = jsStringPolyfill;
    importsObj[""] = stringConstants;
    return await WebAssembly.instantiate(wasmFileURL, importsObj);
  }
${optsAt}`);
let main = readFileSync(join(opt, "main.js"), "utf8");
const imp = 'import { load as __load } from "./__loader.js";';
once(main, imp, "main.js");
once(main, '(await __load("./main.wasm",', "main.js");
main = main.replace(imp + "\n", "").replace('(await __load("./main.wasm",', "(await __load(__ranaWasm,");
writeFileSync(join(out, "rana_worker.js"), `// SPDX-License-Identifier: MPL-2.0. Rana for Cloudflare Workers: the Scala.js output with its loader
// (tools/dist-workers.mjs). rana.wasm is compiled by the host.
import __ranaWasm from "./rana.wasm";

// the js-string builtins (https://github.com/WebAssembly/js-string-builtins) as JS functions, for a module compiled
// without them; only those the Scala.js output imports (none passes arrays)
const jsStringPolyfill = {
  test: (x) => (typeof x === "string" ? 1 : 0),
  fromCharCode: (c) => String.fromCharCode(c & 0xffff),
  fromCodePoint: (c) => String.fromCodePoint(c >>> 0),
  charCodeAt: (s, i) => s.charCodeAt(i >>> 0),
  codePointAt: (s, i) => s.codePointAt(i >>> 0),
  length: (s) => s.length,
  concat: (a, b) => a + b,
  substring: (s, a, b) => { a >>>= 0; b >>>= 0; return (a > s.length || a > b) ? "" : s.substring(a, b); },
  equals: (a, b) => (a === b ? 1 : 0),
};
// importedStringConstants: "": the name of each import is the string
const stringConstants = new Proxy({}, { get: (_, k) => k });
${loader}
${main}`);
console.log(`${out}: rana.wasm ${readFileSync(join(out, "rana.wasm")).length} bytes`);
