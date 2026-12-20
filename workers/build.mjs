// A70 prototype: lay out a Worker that runs one Ranuncula program (a temporary script; `rana bundle --target
// workers` later). usage: node workers/build.mjs PROGRAM.bin OUT_DIR [--name NAME]
//   PROGRAM.bin  the checked program (java -cp ... rana.ServerTool bundle FILE.rncl PROGRAM.bin)
// Needs `sbt ranaJS/fullLinkJS` and tools/dist-browser.sh (the body after wasm-opt, in target/browser-dist or
// dist/browser). Writes OUT_DIR/{rana.wasm, rana_worker.js, program.bin, worker.mjs, wrangler.toml} and, for
// measurements in Node.js, rana_node.js (the same code with the body compiled without js-string builtins).
import { readFileSync, writeFileSync, mkdirSync, readdirSync, copyFileSync, existsSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const [bin, out, ...rest] = process.argv.slice(2);
if (!bin || !out) { console.error("usage: node workers/build.mjs PROGRAM.bin OUT_DIR [--name NAME]"); process.exit(2); }
const name = rest[0] === "--name" ? rest[1] : "rana-worker";
const opt = join(root, "rana/js/target/scala-3.10.1/rana-opt");
let distDir = [join(root, "target/browser-dist"), join(root, "dist/browser")].find(d => existsSync(d));
const body = readdirSync(distDir).find(f => /^code-.*\.wasm$/.test(f));
mkdirSync(out, { recursive: true });
copyFileSync(join(distDir, body), join(out, "rana.wasm"));
copyFileSync(bin, join(out, "program.bin"));

function once(text, pat, what) {
  const n = text.split(pat).length - 1;
  if (n !== 1) throw new Error(`${what}: ${n} occurrences of ${JSON.stringify(pat)} (expected 1)`);
}
let loader = readFileSync(join(opt, "__loader.js"), "utf8");
const optsAt = "  const options = {";
once(loader, optsAt, "__loader.js");
once(loader, "export async function load(", "__loader.js");
// a module the host compiled (Workers: no compiling from bytes at run time, so no compile options either):
// the js-string builtins and the string constants become ordinary imports, given here
loader = loader.replace("export async function load(", "async function __load(").replace(optsAt, `  if (wasmFileURL instanceof WebAssembly.Module) {
    importsObj["wasm:js-string"] = jsStringPolyfill;
    importsObj[""] = stringConstants;
    return await WebAssembly.instantiate(wasmFileURL, importsObj);
  }
${optsAt}`);
const polyfill = `
// the js-string builtins (https://github.com/WebAssembly/js-string-builtins) as JS functions, for a module compiled
// without them; only those the Scala.js output imports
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
`;
let main = readFileSync(join(opt, "main.js"), "utf8");
const imp = 'import { load as __load } from "./__loader.js";';
once(main, imp, "main.js");
once(main, '(await __load("./main.wasm",', "main.js");
main = main.replace(imp + "\n", "");
const assemble = (head, arg) => head + polyfill + loader + "\n" + main.replace('(await __load("./main.wasm",', `(await __load(${arg},`);
writeFileSync(join(out, "rana_worker.js"),
  assemble('// Rana for a Worker: the Scala.js output with its loader. rana.wasm is compiled by the host.\nimport __ranaWasm from "./rana.wasm";\n', "__ranaWasm"));
writeFileSync(join(out, "rana_node.js"),
  assemble('// the same, for Node.js measurements: the body compiled without js-string builtins, as in a Worker\nimport { readFileSync as __rf } from "node:fs";\nconst __ranaWasm = new WebAssembly.Module(__rf(new URL("./rana.wasm", import.meta.url)));\n', "__ranaWasm"));
copyFileSync(join(root, "stdext/regex.wasm"), join(out, "regex.wasm"));
for (const f of ["worker.mjs", "t0.mjs", "host.mjs"]) copyFileSync(join(root, "workers", f), join(out, f));
writeFileSync(join(out, "wrangler.toml"), `name = "${name}"
main = "worker.mjs"
compatibility_date = "2026-12-01"
# program.bin is read as an ArrayBuffer; rana.wasm is a module compiled by Cloudflare (CompiledWasm, the default)
rules = [{ type = "Data", globs = ["**/*.bin"], fallthrough = true }]
`);
console.log(`${out}: rana.wasm ${readFileSync(join(out, "rana.wasm")).length} bytes, program.bin ${readFileSync(join(out, "program.bin")).length} bytes`);
