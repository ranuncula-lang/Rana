// Rana, WebAssembly version: loads code-*.wasm, which is beside this file, and does what a program needs from the page.
// rana.js uses it. tools/dist-browser.sh puts the name of the file in place of code-HASH.

const url = new URL("./code-HASH.wasm", import.meta.url);

async function compile() {
  if (url.protocol === "file:") {
    const { readFile } = await import("node:fs/promises");
    return WebAssembly.compile(await readFile(url));
  }
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url} cannot be loaded (${response.status})`);
  // compileStreaming needs a server that sends the type application/wasm
  const isWasm = response.headers.get("content-type")?.startsWith("application/wasm");
  return isWasm ? WebAssembly.compileStreaming(response) : WebAssembly.compile(await response.arrayBuffer());
}

const module = await compile();

const encoder = new TextEncoder();
const bytes = (t) => (typeof t === "string" ? encoder.encode(t) : t);
const text = (b) => new TextDecoder("utf-8", { ignoreBOM: true }).decode(b);

/** The bytes of a list, and the parts of one: each part comes after its length in four bytes. */
function pack(list) {
  const parts = list.map(bytes);
  const all = new Uint8Array(parts.reduce((n, p) => n + 4 + p.length, 0));
  const numbers = new DataView(all.buffer);
  let at = 0;
  for (const p of parts) {
    numbers.setUint32(at, p.length, true);
    all.set(p, at + 4);
    at += 4 + p.length;
  }
  return all;
}

function unpack(all) {
  const numbers = new DataView(all.buffer, all.byteOffset);
  const parts = [];
  for (let at = 0; at < all.length; ) {
    const length = numbers.getUint32(at, true);
    parts.push(all.subarray(at + 4, at + 4 + length));
    at += 4 + length;
  }
  return parts;
}

/** An instance of the module. */
class Rana {
  exports = new WebAssembly.Instance(module, {}).exports;

  give(input) {
    const place = this.exports.input(input.length);
    new Uint8Array(this.exports.memory.buffer, place, input.length).set(input);
  }

  /** a copy, because the next call can change it */
  output() {
    const { memory, output, output_len } = this.exports;
    return new Uint8Array(memory.buffer, output(), output_len()).slice();
  }
}

// ---------------- instances ----------------

/** An instance that is not in use. A call that waits keeps its own. */
let idle = null;

/** The memory of an instance does not get smaller. One with more than this many bytes is not used again. */
const MAX_IDLE = 64 * 1024 * 1024;

function release(rana) {
  if (rana.exports.memory.buffer.byteLength <= MAX_IDLE) idle = rana;
}

/** Calls `f` with an instance. After an exception the instance is not used again. */
function use(f) {
  const rana = idle ?? new Rana();
  idle = null;
  const result = f(rana);
  release(rana);
  return result;
}

/** Module files for `extern`, by path. */
export const provided = new Map();

const program = (source) => [source, ...[...provided].flat()];

export const about = use((rana) => {
  rana.exports.about();
  return JSON.parse(text(rana.output()));
});

export const tokenize = (source) =>
  use((rana) => {
    rana.give(pack([source]));
    rana.exports.tokenize();
    const numbers = new Uint32Array(rana.output().buffer);
    const token = (_, i) => ({ from: numbers[3 * i], to: numbers[3 * i + 1], kind: about.tokenKinds[numbers[3 * i + 2]] });
    return Array.from({ length: numbers.length / 3 }, token);
  });

export const check = (source) =>
  use((rana) => {
    rana.give(pack(program(source)));
    rana.exports.check();
    return JSON.parse(text(rana.output()));
  });

// ---------------- runs ----------------

/** The wasm modules of a program (`extern`), which run with the WebAssembly of the page. */
class Modules {
  compiled = new Map();
  /** the instances for the functions that return computations */
  kept = new Map();

  /** a new instance of a module, set up with `_initialize` if the module has it */
  start(path) {
    if (!this.compiled.has(path)) {
      const file = provided.get(path) ?? provided.get(`./${path}`);
      this.compiled.set(path, new WebAssembly.Module(file));
    }
    const { exports } = new WebAssembly.Instance(this.compiled.get(path), {});
    exports._initialize?.();
    return exports;
  }

  call(path, name, isIo, args) {
    if (isIo && !this.kept.has(path)) this.kept.set(path, this.start(path));
    const x = isIo ? this.kept.get(path) : this.start(path);
    const place = x.alloc(args.length) >>> 0;
    new Uint8Array(x.memory.buffer).set(args, place);
    const result = x[name](place, args.length) >>> 0;
    const size = x.memory.buffer.byteLength;
    if (result + 8 > size) throw new Error("the result location is outside the memory");
    const numbers = new DataView(x.memory.buffer);
    const [at, length] = [numbers.getUint32(result, true), numbers.getUint32(result + 4, true)];
    if (at + length > size) throw new Error("the result bytes are outside the memory");
    const value = new Uint8Array(x.memory.buffer, at, length).slice();
    if (x.dealloc) {
      x.dealloc(place, args.length);
      x.dealloc(at, length);
    }
    return value;
  }
}

const number = (n) => new Uint8Array(new Float64Array([n]).buffer);

/** The answer to a request of the machine: bytes. */
function answer([name, ...parts], modules) {
  switch (text(name)) {
    case "call": {
      const [path, fn, io, args] = parts;
      return modules.call(text(path), text(fn), io.length > 0, args);
    }
    case "now":
      return number(Date.now());
    case "monotonic":
      return number(performance.now());
    case "utc-offset":
      return number(-new Date().getTimezoneOffset());
    case "random":
      return crypto.getRandomValues(new Uint8Array(32));
    default:
      throw new Error(`rana_web.js: unknown request ${text(name)}`);
  }
}

const message = (e) => String((e instanceof Error && e.message) || e);

/** Runs a program with `start`. It yields the milliseconds that the program sleeps, and returns the result. */
function* steps(rana, start) {
  const modules = new Modules();
  let isWaiting = start();
  while (isWaiting) {
    const request = unpack(rana.output());
    let [kind, input] = [0, new Uint8Array()];
    try {
      if (text(request[0]) === "sleep") yield Number(text(request[1]));
      else input = answer(request, modules);
    } catch (e) {
      [kind, input] = [1, bytes(message(e))];
    }
    rana.give(input);
    isWaiting = rana.exports.answer(kind);
  }
  return JSON.parse(text(rana.output()));
}

function finish(run) {
  let step = run.next();
  while (!step.done) step = run.throw(new Error("a host operation that finishes later was started where the run cannot wait"));
  return step.value;
}

const startOfRun = (rana, source, { stdin, args, maxMemoryBytes }) => () => {
  rana.give(pack([stdin, pack(args), ...program(source)]));
  return rana.exports.run(maxMemoryBytes);
};

export const run = (source, options) => use((rana) => finish(steps(rana, startOfRun(rana, source, options))));

/** `run`, but the program may wait. Other calls can come in between. */
export async function runAsync(source, options) {
  const rana = idle ?? new Rana();
  idle = null;
  const run = steps(rana, startOfRun(rana, source, options));
  let step = run.next();
  while (!step.done) {
    const ms = step.value;
    await new Promise((resolve) => setTimeout(resolve, ms));
    step = run.next();
  }
  release(rana);
  return step.value;
}

export const test = (source) =>
  use((rana) => {
    const start = () => {
      rana.give(pack(program(source)));
      return rana.exports.test();
    };
    return finish(steps(rana, start));
  });
