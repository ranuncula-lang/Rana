# WASI 0.1 tests

`tools/test-wasi.sh` runs these programs and compares their output with `expected/`, recorded with the OCaml
rana 0.11.0 (wasmtime). `ext/` is the extension they call (`wasm32-wasip1`; rebuild with
`cargo build --release --target wasm32-wasip1` in `ext/` and copy `wasi_check.wasm` to `wasm_modules/`).

`sandbox.py`, which `tools/test-wasi.sh` runs too, calls WASI through `sandbox/calls.rs` (`wasm_modules/wasi_calls.wasm`; the
command that builds it is at its top). It checks that no path leads out of the folder, by any call, also while another
process replaces a folder on the way by a link, and what the calls on files and folders give.

Programs listed in `expected/DIFFERENCES` are not recorded from the OCaml rana, because Rana 0.12 differs on
purpose:

- `input-shared`: the program reads a line of standard input, then the extension reads the rest. The OCaml rana
  has already buffered the whole input, so the extension reads nothing; Rana 0.12 gives the extension the
  input that follows the line.
