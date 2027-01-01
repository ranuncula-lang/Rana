// The loader that wasm_of_ocaml writes knows Node.js, where it reads files with `require`, and browsers, where it
// fetches the module and compiles it with the builtins for strings. A Worker can do neither: the host has compiled
// rana.wasm. So the loader, which brings JavaScript functions in place of the builtins, runs here as in a browser
// (workerd has a `process` too) with these replaced:
import rana from "./rana.wasm";

const { fetch, process } = globalThis;
const { instantiateStreaming } = WebAssembly;
globalThis.process = undefined;
globalThis.fetch = () => null;
WebAssembly.instantiateStreaming = async (_, imports) => ({ instance: new WebAssembly.Instance(rana, imports) });

export const ready = new Promise((resolve) => {
  globalThis.__ranaReady = (load) => {
    Object.assign(globalThis, { fetch, process });
    WebAssembly.instantiateStreaming = instantiateStreaming;
    delete globalThis.__ranaReady;
    resolve(load);
  };
});
