// Runs sources with rana_machine.wasm, in a browser or in Node.js.

const bytes = (t) => (typeof t === "string" ? new TextEncoder().encode(t) : t);

/** The input of `run_sources`: each text after its length in four bytes. */
export function pack({ stdin = "", args = [], files, modules = [] }) {
  const parts = [stdin, args.map((a) => a + "\0").join(""), ...files.flat(), ...modules.flat()].map(bytes);
  const all = new Uint8Array(parts.reduce((n, p) => n + 4 + p.length, 0));
  let at = 0;
  for (const p of parts) {
    new DataView(all.buffer).setUint32(at, p.length, true);
    all.set(p, at + 4);
    at += 4 + p.length;
  }
  return all;
}

/** The parts of a list as `pack` writes it. */
function unpack(list) {
  const parts = [];
  for (let at = 0; at < list.length; ) {
    const len = new DataView(list.buffer, list.byteOffset).getUint32(at, true);
    parts.push(list.slice(at + 4, at + 4 + len));
    at += 4 + len;
  }
  return parts;
}

/** Runs the functions of wasm modules (`extern`) with the WebAssembly of this host. `modules`: a list of [path, bytes]. */
class Modules {
  constructor(modules) {
    this.files = new Map(modules);
    this.compiled = new Map();
    /** the instances for the functions that return computations */
    this.kept = new Map();
  }

  /** a new instance of a module, set up with `_initialize` if the module has it */
  start(path) {
    if (!this.compiled.has(path)) this.compiled.set(path, new WebAssembly.Module(this.files.get(path)));
    const { exports } = new WebAssembly.Instance(this.compiled.get(path), {});
    exports._initialize?.();
    return exports;
  }

  /** Returns the kind and the input of `answer`. */
  call(path, name, isIo, args) {
    try {
      if (isIo && !this.kept.has(path)) this.kept.set(path, this.start(path));
      return [0, this.pass(isIo ? this.kept.get(path) : this.start(path), name, args)];
    } catch (e) {
      return [1, bytes(e instanceof Error ? e.message : String(e))];
    }
  }

  pass(x, name, args) {
    if (!(x.memory instanceof WebAssembly.Memory)) throw new Error("the module does not export memory");
    const place = x.alloc(args.length);
    new Uint8Array(x.memory.buffer).set(args, place >>> 0);
    const result = x[name](place, args.length);
    const numbers = new DataView(x.memory.buffer);
    const [at, len] = [numbers.getInt32(result >>> 0, true), numbers.getInt32((result >>> 0) + 4, true)];
    const all = new Uint8Array(x.memory.buffer);
    if ((at >>> 0) + (len >>> 0) > all.length) throw new Error("the result bytes are outside the memory");
    const value = all.slice(at >>> 0, (at >>> 0) + (len >>> 0));
    if (x.dealloc) {
      x.dealloc(place, args.length);
      x.dealloc(at, len);
    }
    return value;
  }
}

/**
 * Checks and runs a program. `files` is a list of [name, text], `modules` is a list of [path, bytes] with the wasm modules
 * that the program names (they cannot have imports), `mode` is "run", "check" or "test", and `check` is 0 or
 * collects before each `check`th allocation. `text` is `output` and what the program wrote, or `error` and the message.
 */
export function runSources(module, { mode = "run", check = 0, ...program }) {
  // a fresh instance, so the size of its memory is the most that this run used
  const x = new WebAssembly.Instance(module, {}).exports;
  const give = (input) => {
    const at = x.input(input.length);
    new Uint8Array(x.memory.buffer, at, input.length).set(input);
  };
  const read = (at, len) => new TextDecoder("utf-8", { ignoreBOM: true }).decode(new Uint8Array(x.memory.buffer, at, len));
  const modules = new Modules(program.modules ?? []);
  give(pack(program));
  let isWaiting = x.run_sources(["run", "check", "test"].indexOf(mode), check, program.files.length);
  while (isWaiting) {
    const [path, name, io, args] = unpack(new Uint8Array(x.memory.buffer, x.text_ptr(), x.text_len()));
    const text = (b) => new TextDecoder().decode(b);
    const [kind, input] = modules.call(text(path), text(name), io.length > 0, args);
    give(input);
    isWaiting = x.answer(kind);
  }
  return {
    text: read(x.text_ptr(), x.text_len()),
    warnings: read(x.warnings_ptr(), x.warnings_len()),
    memoryKiB: x.memory.buffer.byteLength / 1024,
    collections: Number(x.collections()),
  };
}
