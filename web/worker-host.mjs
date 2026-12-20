// SPDX-License-Identifier: MPL-2.0. Rana for Cloudflare Workers (rana bundle --target workers): what the browser
// build makes with eval elsewhere, written here as code (a Worker cannot make code from strings), and the modules
// the host compiled (a Worker cannot compile wasm from bytes): the standard extension, and those of `extern`, which
// worker.mjs adds to `modules` by the names that program.bin uses.
import regex from "./regex.wasm";

export const modules = { "stdext/regex": regex };

const describe = (m) => [0, m,
  WebAssembly.Module.imports(m).map((d) => [d.module, d.name]),
  WebAssembly.Module.exports(m).filter((d) => d.kind === "function").map((d) => d.name)];

globalThis.__ranaHost = {
  modules,
  describe,
  load: (bytes) => [1, "a Worker cannot compile wasm from bytes at run time (give the module with the Worker)"],
  call: (m, fname, args, io, shared) => {
    try {
      let ex;
      if (io && shared.inst) ex = shared.inst;
      else {
        ex = new WebAssembly.Instance(m, {}).exports;
        if (typeof ex._initialize === "function") ex._initialize();
        if (io) shared.inst = ex;
      }
      if (typeof ex.alloc !== "function") return [1, "the module does not export alloc : (i32) -> i32"];
      if (typeof ex[fname] !== "function") return [1, "the module does not export the function " + fname + " : (i32, i32) -> i32"];
      const p = ex.alloc(args.length) >>> 0;
      new Uint8Array(ex.memory.buffer).set(args, p);
      const r = ex[fname](p, args.length) >>> 0;
      const buf = ex.memory.buffer;
      if (r + 8 > buf.byteLength) return [1, "the result location is outside the memory"];
      const dv = new DataView(buf);
      const pos = dv.getUint32(r, true), len = dv.getUint32(r + 4, true);
      if (pos + len > buf.byteLength) return [1, "the result bytes are outside the memory"];
      const out = new Uint8Array(buf, pos, len).slice();
      if (typeof ex.dealloc === "function") { ex.dealloc(p, args.length); ex.dealloc(pos, len); }
      return [0, out];
    } catch (e) { return [1, String((e && e.message) || e)]; }
  },
  abi: (m) => {
    try {
      const ex = new WebAssembly.Instance(m, {}).exports;
      const f = ex.ranuncula_abi_version;
      if (typeof f !== "function" || f.length !== 0) return [1];
      const v = f();
      if (typeof v !== "number") return [1];
      return [0, v];
    } catch (e) { return [2, String((e && e.message) || e)]; }
  },
  heap: () => -1,
};
