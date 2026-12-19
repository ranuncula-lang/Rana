# WASI 0.1 tests

`tools/test-wasi.sh` runs these programs and compares their output with `expected/`, recorded with the OCaml
rana 0.11.0 (wasmtime). `ext/` is the extension they call (`wasm32-wasip1`; rebuild with
`cargo build --release --target wasm32-wasip1` in `ext/` and copy `wasi_check.wasm` to `wasm_modules/`).

Programs listed in `expected/DIFFERENCES` are not recorded from the OCaml rana, because Rana-Scala differs on
purpose:

- `input-shared`: the program reads a line of standard input, then the extension reads the rest. The OCaml rana
  has already buffered the whole input, so the extension reads nothing; Rana-Scala gives the extension the
  input that follows the line.
