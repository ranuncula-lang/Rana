// SPDX-License-Identifier: MPL-2.0. Rana for Cloudflare Workers (rana bundle --target workers): the host's part.
//
// The loader that wasm_of_ocaml writes (rana_worker.js) knows Node.js, where it reads files with `require`, and browsers,
// where it fetches the module and compiles it with the builtins for strings. A Worker can do neither: the host has
// compiled rana.wasm. So the loader, which brings JavaScript functions in place of the builtins, runs as in a browser
// (workerd has a `process` too) with these replaced:
import rana from "./rana.wasm";

const { fetch, process } = globalThis;
const { instantiateStreaming } = WebAssembly;
globalThis.process = undefined;
globalThis.fetch = () => null;
WebAssembly.instantiateStreaming = async (_, imports) => ({ instance: new WebAssembly.Instance(rana, imports) });

const ready = new Promise((resolve) => {
  globalThis.__ranaReady = (load) => {
    Object.assign(globalThis, { fetch, process });
    WebAssembly.instantiateStreaming = instantiateStreaming;
    delete globalThis.__ranaReady;
    resolve(load);
  };
});

const pairs = (flat) => Array.from({ length: flat.length / 2 }, (_, i) => [flat[2 * i], flat[2 * i + 1]]);

/** Http.send; redirects are followed by fetch */
async function send(method, url, headers, body) {
  try {
    const init = { method, headers: pairs(headers), redirect: "follow" };
    if (body.length > 0 && method !== "GET" && method !== "HEAD") init.body = body;
    const r = await fetch(url, init);
    return { status: r.status, headers: [...r.headers].flat(), body: new Uint8Array(await r.arrayBuffer()) };
  } catch (e) {
    return { error: `${url}: the request failed (${e?.message ?? e}); the server may be unreachable` };
  }
}

/** Reads program.bin. Gives handle(method, url, headers, body): a Promise of { status, headers, body }, which is rejected
  * with the text for the log. `modules` has the modules of `extern` by name; out and err take the lines of the output. */
export async function start(program, modules, out, err) {
  const load = await ready;
  let run = load(program, modules);
  return (method, url, headers, body) => new Promise((resolve, reject) => {
    const step = (f) => {
      try { f(); } catch (e) {
        // an error of the engine, such as an overflow of its stack, may leave values half evaluated: start again
        run = undefined;
        reject(`${method} ${url}: ` + (e instanceof RangeError
          ? "runtime error [R0016]: the call stack overflowed (recursion is too deep)" : `internal error: ${e?.message ?? e}`));
      }
    };
    const fetching = (m, u, h, b, next) => { send(m, u, h, b).then((r) => step(() => next(r))); };
    const finish = (r) => (r.error === undefined ? resolve({ ...r, headers: pairs(r.headers) }) : reject(r.error));
    step(() => {
      run ??= load(program, modules);
      run(fetching, out, err, method, url, headers.flat(), body, finish);
    });
  });
}
