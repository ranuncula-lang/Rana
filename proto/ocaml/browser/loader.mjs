// SPDX-License-Identifier: MPL-2.0. Rana, licensed under the Mozilla Public License 2.0; the notices of the
// software it contains are in THIRD-PARTY-NOTICES.txt (https://github.com/ranuncula-lang/Rana).
//
// Rana in OCaml, the browser version: the output of wasm_of_ocaml as an ES module. Read by rana.js; CODE is beside it.
//
// The loader of wasm_of_ocaml is a classic script: it finds its module from document.currentScript, or with `require`
// on Node.js. Here it sees a global object without `process`, so that it runs as in a browser, and this module gives it
// the code. Nothing of the page's own globals is changed.
async function instantiate(imports, options) {
  const url = new URL("./CODE", import.meta.url);
  if (url.protocol === "file:") {
    const { readFile } = await import("node:fs/promises");
    return WebAssembly.instantiate(await readFile(url), imports, options);
  }
  const response = await fetch(url);
  if (!response.ok) throw new Error(`cannot load ${url}: HTTP status ${response.status}`);
  return response.headers.get("content-type") === "application/wasm"
    ? WebAssembly.instantiateStreaming(response, imports, options)
    : WebAssembly.instantiate(await response.arrayBuffer(), imports, options);
}

const api = await new Promise((resolve, reject) => {
  const own = { process: undefined, __ranaReady: resolve };
  // a function of the browser, such as setTimeout, wants the real global object as its `this`; a class has a prototype
  const real = (v) => (typeof v === "function" && !("prototype" in v) ? v.bind(globalThis) : v);
  const scope = new Proxy(own, { get: (_, k) => (k in own ? own[k] : real(globalThis[k])) });
  const wasm = Object.create(WebAssembly, {
    instantiateStreaming: { value: (_, imports, options) => instantiate(imports, options).catch((e) => { reject(e); throw e; }) },
  });
  (function (globalThis, WebAssembly, fetch) {
    // LOADER
  })(scope, wasm, () => null);
});
export default api;
