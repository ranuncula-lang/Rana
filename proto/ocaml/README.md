# Rana in OCaml (prototype)

An experiment: can one OCaml code base give both a native binary and a WASM one? It is not part of a release, and no
decision to move has been made. The main implementation is the Scala one; this is a port of its core (0.16.3).

It has the parser, the type checker, the optimizer, the lazy evaluator and the built-ins that the tests need.
`Regex` runs in plain OCaml (`src/rx.ml`). `extern` works in the programs of `experiments/extern`, which add a wasm
engine; `bin/main.ml` has none (E0705). `Http`, `serve`, `bundle`, `fmt`, `doc`, `repl` and `lsp` are missing.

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
that evaluate their arguments run the machine inside themselves and so use the stack of the host. At most
`Machine.max_nested` such runs are inside each other; beyond that, a built-in is left, what it needs is evaluated on the
heap, and it is called again from its start. That takes quadratic time for a long list with many unevaluated elements,
which a built-in written with `Machine.need` avoids (`Text.join`). The parser and the checker still use the host's stack;
on WASM an overflow of it stops the program, and OCaml cannot catch it there.

The WASM runtime does not report the size of the heap. For the memory limit (`RANA_MAX_MEMORY`) the WASI version counts
what the evaluator can reach (`src/live.ml`); by default it stops at 1 GB, since the heap of wasmtime ends at 4 GiB and
its collector copies.

## Experiments

They are built only with `RANA_VENDOR=yes RANA_ROOT=$PWD`, after `experiments/fetch.sh` (but for `snapshot`).

- `experiments/extern/`: the program with a wasm engine: `spec` (the reference interpreter, in OCaml), `wasm3`,
  `wasmtime` (its C API, linked statically), `capi` (any engine with the standard `wasm.h`; here wasmi, built by `cargo
  build --release` in `experiments/wasmi` and copied to `vendor/wasmi/`, with the `include` folder of the crate
  wasmi_c_api_impl), and `js` (the WASM version on Node.js, which uses JavaScript's `WebAssembly`).
- `experiments/regex/`: `fuzz.py` compares `src/rx.ml`, or ocaml-re, with Rust's regex (`oracle/`) on random patterns.
  `experiments/regex-tables.py` makes `src/rx_tables.ml`.
- `experiments/snapshot/`: the checked prelude stored in the program with `Marshal`: `native/`, and `build-wasm.sh`.
