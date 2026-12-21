// Run a Ranuncula program with the browser build (Scala.js WebAssembly) under Node.js.
// usage: node tools/rana-node.mjs [--dist DIR] FILE.rana
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const args = process.argv.slice(2);
let dist = new URL("../rana/js/target/scala-3.10.1/rana-opt/", import.meta.url).pathname;
if (args[0] === "--dist") { dist = args[1]; args.splice(0, 2); }
const rana = await import(pathToFileURL(resolve(dist, "main.js")).href);
const file = args[0];
const out = [];
// buffer output and write it in large pieces (one write per line is slow in Node)
const flush = () => { if (out.length) { process.stdout.write(out.join("")); out.length = 0; } };
const repeat = Number(process.env.RANA_REPEAT || 1);
for (let i = 1; i < repeat; i++) await rana.run(file, readFileSync(file, "utf8"), () => {}, () => {});
const t0 = performance.now();
const code = await rana.run(file, readFileSync(file, "utf8"),
  (s) => { out.push(s); if (out.length > 1000) flush(); },
  (s) => { flush(); process.stderr.write(s); });
flush();
if (process.env.RANA_TIME) process.stderr.write(`rana: load and run ${(performance.now() - t0).toFixed(1)} ms\n`);
process.exitCode = code;
