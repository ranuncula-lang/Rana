# Rana in OCaml (prototype)

An experiment: can one OCaml code base give both a native binary and a WASM one? It is not part of a release, and no
decision to move has been made. The main implementation is the Scala one; this is a port of its core (0.16.3).

It has the parser, the type checker, the optimizer, the lazy evaluator and the built-ins that the tests need.
It does not have `extern` (E0999), running `Regex` (R0998), `Http`, `serve`, `bundle`, `fmt`, `doc`, `repl` and `lsp`.

- `src/`: the implementation, without dependencies. `prelude.rana` is a copy of the one of the Scala version.
- `bin/main.ml`: the native program. `bin/wasm.ml`: the WASM one.
- `test/compare.py`: runs all of `tests/` with the Scala version and this one, and compares exit code and output.

## Build

Needs OCaml 5.4 and dune 3.17; for WASM also wasm_of_ocaml-compiler 6.5 and Binaryen.

```bash
dune build
```

```bash
./build-wasm.sh
```

`dist/rana-wasi.assets/code.wasm` runs by itself in wasmtime 52 (`wasmtime run --dir=. dist/rana-wasi.assets/code.wasm run
FILE`). `dist/rana-wasi.js` runs the same module through `node:wasi` and needs Node.js 24 (22 traps at the first OCaml
exception). `dist/rana-node.js` uses the JavaScript runtime of wasm_of_ocaml and works with Node.js 22 too.

## Design

The evaluator keeps its continuation on the heap, so the depth of ordinary recursion depends on memory only. Built-ins
that evaluate their arguments (`Text.join`, `inspect`, ...), the parser and the checker use the stack of the host. On
WASM an overflow of that stack stops the program: OCaml cannot catch it there. The memory limit (`RANA_MAX_MEMORY`) has
no effect on WASM, where the runtime does not report the size of the heap.
