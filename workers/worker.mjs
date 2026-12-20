// A70 prototype: a Worker whose fetch handler runs the entry of a checked Ranuncula program
// (Request -> Eff {Http Io} Response). The program is read once per isolate, at the first request.
// /__rana gives the version and the measurements (the times use performance.now, which a deployed Worker
// advances only after I/O; wrangler dev advances it in milliseconds).
import "./t0.mjs";
import "./host.mjs";
import * as rana from "./rana_worker.js";
import ranaModule from "./rana.wasm";
import program from "./program.bin";

const startupMs = performance.now() - globalThis.__ranaT0;
let loaded = null;
let loadMs = 0;
const times = [];
function load() {
  if (loaded === null) {
    const t = performance.now();
    loaded = rana.workerLoad(new Uint8Array(program), (s) => console.log(s), (s) => console.error(s));
    loadMs = performance.now() - t;
  }
  return loaded;
}

function caps() {
  const r = { jsTag: typeof WebAssembly.JSTag !== "undefined" };
  try { new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])); r.compileFromBytes = "allowed"; }
  catch (e) { r.compileFromBytes = String(e); }
  const imps = WebAssembly.Module.imports(ranaModule);
  r.jsStringImports = imps.filter((i) => i.module === "wasm:js-string").length;
  r.stringConstantImports = imps.filter((i) => i.module === "").length;
  return r;
}

export default {
  async fetch(request) {
    const info = load();
    const u = new URL(request.url);
    if (u.pathname === "/__rana") {
      const sorted = [...times].sort((a, b) => a - b);
      return Response.json({ version: rana.version, startupMs, loadMs, load: info, caps: caps(), requests: times.length,
        meanMs: times.reduce((a, b) => a + b, 0) / Math.max(1, times.length), medianMs: sorted[sorted.length >> 1] ?? 0,
        maxMs: sorted[sorted.length - 1] ?? 0 });
    }
    const body = new Uint8Array(await request.arrayBuffer());
    const t = performance.now();
    try {
      const r = await rana.workerHandle(request.method, u.pathname + u.search, [...request.headers], body);
      times.push(performance.now() - t);
      return new Response(r.body, { status: r.status, headers: r.headers });
    } catch (e) {
      console.error(String(e));
      return new Response("internal error\n", { status: 500 });
    }
  },
};
