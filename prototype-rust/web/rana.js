// Runs sources with rana_machine.wasm, in a browser or in Node.js.

/** The input of `run_sources`: each text after its length in four bytes. */
export function pack({ stdin = "", args = [], files }) {
  const bytes = (t) => (typeof t === "string" ? new TextEncoder().encode(t) : t);
  const parts = [bytes(stdin), bytes(args.map((a) => a + "\0").join("")), ...files.flat().map(bytes)];
  const all = new Uint8Array(parts.reduce((n, p) => n + 4 + p.length, 0));
  let at = 0;
  for (const p of parts) {
    new DataView(all.buffer).setUint32(at, p.length, true);
    all.set(p, at + 4);
    at += 4 + p.length;
  }
  return all;
}

/**
 * Checks and runs a program. `files` is a list of [name, text], `mode` is "run", "check" or "test", and `check` is 0 or
 * collects before each `check`th allocation. `text` is `output` and what the program wrote, or `error` and the message.
 */
export function runSources(module, { mode = "run", check = 0, ...program }) {
  // a fresh instance, so the size of its memory is the most that this run used
  const x = new WebAssembly.Instance(module, {}).exports;
  const input = pack(program);
  const at = x.input(input.length);
  new Uint8Array(x.memory.buffer, at, input.length).set(input);
  x.run_sources(["run", "check", "test"].indexOf(mode), check);
  const read = (at, len) => new TextDecoder("utf-8", { ignoreBOM: true }).decode(new Uint8Array(x.memory.buffer, at, len));
  return {
    text: read(x.text_ptr(), x.text_len()),
    warnings: read(x.warnings_ptr(), x.warnings_len()),
    memoryKiB: x.memory.buffer.byteLength / 1024,
    collections: Number(x.collections()),
  };
}
