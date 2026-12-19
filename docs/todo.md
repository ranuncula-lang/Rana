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

- `rana check` lists the operations of the effects of a namespace in declaration order. The OCaml
  rana lists them in the order of `Hashtbl.iter` over the namespace's types (hash order). The
  reference does not fix this order; the case f05_spec_effect_decl expects the hash order and is
  the one OCaml case that fails.
- Wasm extensions get a subset of WASI 0.1: arguments, environment variables, `fd_write` to
  standard output and error, `proc_exit`. Other WASI functions return ENOSYS (the OCaml rana's
  wasmtime gives all of WASI, with the current folder preopened). Output written by an extension
  is decoded as UTF-8 one write at a time.
- Modules are loaded again (and translated by Chicory again) for each program load.
- Names and environment values that are not valid UTF-8: the JVM decodes them lossily. On Linux
  the environment is read from `/proc/self/environ`; elsewhere invalid values are not detected.
  `Io.list-dir` and `Io.real-path` detect a lossily decoded name because it no longer names the
  file; `Io.glob` does not leave such names out yet.
- The browser build refuses modules with imports (as the OCaml browser build) and has no files,
  processes or standard input.
