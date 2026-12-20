// A70 prototype: startup and request times in Node.js with the files of a Worker (OUT_DIR of build.mjs, built from
// examples/effects.rncl). usage: node workers/bench-node.mjs OUT_DIR polyfill|builtins
// polyfill: the body compiled without js-string builtins, as in a Worker; builtins: the browser build as it is
import { readFileSync } from "node:fs";
const [dir, mode] = process.argv.slice(2);
const t0 = performance.now();
let rana;
if (mode === "polyfill") {
  rana = await import(new URL(dir + "/rana_node.js", "file://" + process.cwd() + "/").href);   // compiles the body without builtins, then instantiates
} else {
  rana = await import(new URL("../rana/js/target/scala-3.10.1/rana-opt/main.js", import.meta.url).href);
}
const t1 = performance.now();
const info = rana.workerLoad(new Uint8Array(readFileSync(dir + "/program.bin")), () => {}, () => {});
const t2 = performance.now();
const res = { mode, importMs: +(t1 - t0).toFixed(1), loadMs: +(t2 - t1).toFixed(2), load: info };
for (const [url, n] of [["/", 2000], ["/fib", 50], ["/text", 200], ["/random", 500]]) {
  const first = performance.now();
  await rana.workerHandle("GET", url, [], new Uint8Array());
  const firstMs = performance.now() - first;
  const ts = [];
  for (let i = 0; i < n; i++) { const t = performance.now(); await rana.workerHandle("GET", url, [], new Uint8Array()); ts.push(performance.now() - t); }
  ts.sort((a, b) => a - b);
  res[url] = { firstMs: +firstMs.toFixed(2), medianMs: +ts[ts.length >> 1].toFixed(3), p90Ms: +ts[Math.floor(ts.length * 0.9)].toFixed(3) };
}
res.heapUsedMB = +(process.memoryUsage().heapUsed / 1048576).toFixed(1);
console.log(JSON.stringify(res));
