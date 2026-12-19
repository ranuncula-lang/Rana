# Later work

## Regex: reusable compiled patterns (decided after stage 2, answer to P3)

- Standard extensions are exempt from "a fresh state for each call": they may keep state as long
  as the results do not change. (The reference would gain one sentence saying so.)
- A `Regex` value carries the number of its compiled pattern; regex.wasm gets new internal
  functions that compile once and match by number. The user-visible `Regex.*` types do not change.
- `compile` is not declared with `Io`.

## User extensions: cost of a fresh instance

A fresh Chicory instance per call costs about 0.4 ms (the module itself is translated once).
Idea: keep a snapshot of the initial linear memory and globals, and write it back into one
instance before each call instead of instantiating again.

## Limits of stage 3

- `rana check` lists the operations of the effects of a namespace in declaration order (decided:
  the reference will say so, and the OCaml rana follows in 0.11.1). The OCaml rana 0.11.0 lists
  them in hash order, so the case f05_spec_effect_decl fails until the submodule moves to 0.11.1.
- **To close before the switch from the OCaml rana:** the reference says that at least the WASI
  0.1 imports are provided. Wasm extensions get only a subset here: arguments, environment
  variables, `fd_write` to standard output and error, `proc_exit`. Other WASI functions return
  ENOSYS, so an extension that reads files works with the OCaml rana (wasmtime, all of WASI, with
  the current folder preopened) and not here. Output written by an extension is decoded as UTF-8
  one write at a time.
- Modules are loaded again (and translated by Chicory again) for each program load.
- Names and environment values that are not valid UTF-8: the JVM decodes them lossily. On Linux
  the environment is read from `/proc/self/environ`; elsewhere invalid values are not detected.
  `Io.list-dir` and `Io.real-path` detect a lossily decoded name because it no longer names the
  file; `Io.glob` does not leave such names out yet.
- The browser build refuses modules with imports (as the OCaml browser build) and has no files,
  processes or standard input.

## Limits of stage 4

- `--max-memory` and `RANA_MAX_MEMORY`: on the JVM the machine compares the used heap with the
  limit every 2^20 steps (after a collection when it is over), and `Num.pow` and `Text.repeat`
  check their result size first. The browser build follows the OCaml browser build: `maxMemoryBytes`
  (default 256 MB) is added to the JS heap in use when evaluation starts, and a run stops when the
  heap is over it at 8 checks in a row (every 65536 steps); in a Worker, where the heap cannot be
  measured, the use is estimated from the machine's stack depth (512 bytes a frame).
- `tools/rana-jvm` under an address-space limit (`ulimit -v` below 8 GiB) starts the JVM with a heap
  of a sixth of the limit, small code and class spaces and the C1 compiler alone.
- `rana lsp` reports types in the order of the last check; after an error it keeps the types of the
  check before for the names it did not reach (as the OCaml rana), but the Scala checker gives no
  types at all for a check that stopped, so hover shows the older types until the error is fixed.
