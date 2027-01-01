// The loader of wasm_of_ocaml in a Worker, as in ../workers/host.mjs, and the two places that JSPI needs: the import that
// gives a Promise (rana_fetch_js of wait.js) and the export through which JavaScript calls OCaml.
import rana from "./rana.wasm";

const { fetch, process } = globalThis;
const { instantiateStreaming } = WebAssembly;
globalThis.process = undefined;
globalThis.fetch = () => null;
export const hasJspi = !!(WebAssembly.Suspending && WebAssembly.promising);
let suspendable = false;
/** calls the OCaml function f, which may wait; gives a Promise */
export const withJspi = (f, ...args) => {
  suspendable = true;
  try { return f(...args); } finally { suspendable = false; }
};
WebAssembly.instantiateStreaming = async (_, imports) => {
  for (const m of Object.values(imports))
    if (Object.hasOwn(m, "rana_fetch_js") && hasJspi) m.rana_fetch_js = new WebAssembly.Suspending(m.rana_fetch_js);
  const exports = { ...new WebAssembly.Instance(rana, imports).exports };
  const { caml_callback } = exports;
  const promising = hasJspi && WebAssembly.promising(caml_callback);
  exports.caml_callback = (...args) => {
    if (!suspendable) return caml_callback(...args);
    suspendable = false; // calls from inside are ordinary
    return promising(...args);
  };
  return { instance: { exports } };
};

export const ready = new Promise((resolve) => {
  globalThis.__ranaReady = (load) => {
    Object.assign(globalThis, { fetch, process });
    WebAssembly.instantiateStreaming = instantiateStreaming;
    delete globalThis.__ranaReady;
    resolve(load);
  };
});
