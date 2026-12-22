// Run rana_machine.wasm in Node.js with the arguments of `rana-machine --capture` (a runner for cases.py).
// usage: node wasm.cjs WASM --capture [--check-gc[=N]] [--test] FILE.rir [ARGUMENT...]   (standard input: the program's)
const fs = require("fs");
const [wasm, ...args] = process.argv.slice(2);
const n = args.findIndex((a) => !a.startsWith("--"));
const [options, file, rest] = [args.slice(0, n), fs.readFileSync(args[n]), args.slice(n + 1)];
const check = options.map((o) => (o === "--check-gc" ? 1 : o.startsWith("--check-gc=") ? Number(o.slice(11)) : 0));
const parts = [file, Buffer.from(rest.map((a) => a + "\0").join("")), fs.readFileSync(0)];
const module_ = new WebAssembly.Module(fs.readFileSync(wasm));
if (WebAssembly.Module.imports(module_).length > 0) throw new Error("the module has imports");
const x = new WebAssembly.Instance(module_, {}).exports;
const input = Buffer.concat(parts);
const at = x.input(input.length);
new Uint8Array(x.memory.buffer, at, input.length).set(input);
x.run_file(parts[0].length, parts[1].length, options.includes("--test") ? 1 : 0, Math.max(0, ...check));
console.log(Buffer.from(x.memory.buffer, x.text_ptr(), x.text_len()).toString());
