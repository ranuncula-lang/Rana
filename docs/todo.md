# Later work

## Regex: reusable compiled patterns (decided after stage 2, answer to P3; done in stage 5)

- Standard extensions are exempt from "a fresh state for each call": they may keep state as long
  as the results do not change. (The reference would gain one sentence saying so.)
- Done: `stdext/regex.wasm` is Rana-Scala's own build (the OCaml version's source plus `new_pattern`,
  `<f>_id` and `dealloc`), called on one kept instance. A `Regex` value (`RegexV`) keeps the number
  of its compiled pattern; the same pattern text always gets the same number. A `#re` literal is
  compiled when it is checked at the syntax stage. Compiled patterns are never freed (one per
  distinct pattern text of a run).
- The OCaml rana still uses its own `stdext/regex.wasm`; when it moves to numbered patterns, the
  two modules can become one again.
- Loading the module on the JVM costs about 250 ms for Chicory's parser (cold JVM), even with the
  translation saved at build time.

## User extensions: cost of a fresh instance

A fresh Chicory instance per call costs about 0.4 ms (the module itself is translated once).
Idea: keep a snapshot of the initial linear memory and globals, and write it back into one
instance before each call instead of instantiating again.

## Limits of stage 3

- `rana check` lists the operations of the effects of a namespace in declaration order (decided:
  the reference will say so, and the OCaml rana follows in 0.11.1). The OCaml rana 0.11.0 lists
  them in hash order, so the case f05_spec_effect_decl fails until the differences of 0.11.1 are taken in (tests/UPSTREAM.md).
- Done in stage 6: WASI 0.1 in full for extensions (`rana.platform.wasi`, Chicory's WASI preview1 taken in
  and changed so that paths are resolved as wasmtime resolves them; see `tests/wasi`). Output written by an
  extension goes out as bytes, as it was written, in order with the program's own output.
- Done in stage 6: a module is parsed and translated once per process. The JVM keeps the last 16
  modules (by the SHA-256 of their bytes) with their translation, so a program loaded again (REPL,
  `rana lsp`, `RANA_REPEAT`) reuses them; every call still gets a fresh instance.
- Names and environment values that are not valid UTF-8: the JVM decodes them lossily. On Linux
  the environment is read from `/proc/self/environ`; elsewhere invalid values are not detected.
  `Io.list-dir` and `Io.real-path` detect a lossily decoded name because it no longer names the
  file, and (done in stage 6) `Io.glob` leaves such names out, as the OCaml rana does.
- On Linux the launchers (`tools/rana-jvm`, `dist/*/bin/rana`) start the JVM with `LC_ALL=C.UTF-8`
  when the locale is not UTF-8, because the JVM turns names outside its file name encoding into `?`.
  The original value is passed in `RANA_SAVED_LC_ALL` and put back for `Io.env`, `Io.env-all` and
  child processes (see `tests/platform`).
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

## Speed after stage 5

- Startup (hello, dist/jvm-jlink with the AOT cache) is about 185 ms on a quiet machine and up to
  about 230 ms when the machine is busy. Of the about 100 ms spent in the process: 16 ms before
  loading, 21 ms lexing (mostly the first use of Scala collection classes), 12 ms parsing, 13 ms
  reading the prelude snapshot, 35 ms checking the program; the rest is under 15 ms.
- Warm evaluation on the JVM: fib25 and sum1m are at or better than the prototype; resume100k is
  about 10% slower (the time is in ordinary built-in calls and the copy of the stack when an
  operation captures its continuation; garbage collection is the same as in the prototype).
- The first `#re` of a run on the JVM costs about 250 ms for Chicory's parser (see Regex above).

## Left for the switch (after stage 6)

- Where the release goes: the playground fetches the four browser files from the release `v<version>` of
  ranuncula-lang/Ranuncula (scripts/fetch-rana.mjs there). Either it reads Rana-Scala's releases, or the
  workflow attaches to the Ranuncula repository (it would need a token).
- The version and tag of the first Rana-Scala release (Driver.scala says 0.11.0, the OCaml rana's number).
- A license for the repository and the bundles (they carry Scala, ASM and Chicory under Apache 2.0 / BSD, and
  an OpenJDK runtime under GPLv2 with the Classpath Exception, whose texts are in runtime/legal).
- The differences of the OCaml rana 0.11.1 (tests/UPSTREAM.md); then f05_spec_effect_decl leaves tests/known-failures.txt.
- Done: the tests of the OCaml repository (tests/cases, the harnesses of cli, lsp and adversarial,
  browser/test) are kept here (tests/UPSTREAM.md); the submodule is gone.
- macOS bundles are not signed or notarized: a bundle downloaded with a browser is quarantined
  (`xattr -dr com.apple.quarantine`), one fetched with curl is not. flake.nix is untested on macOS.
- The browser build needs WasmGC and js-string builtins (the OCaml build needs WasmGC only); check the
  browsers the playground supports.
- Install instructions (site, README of the OCaml repository) and the VS Code extension's notes still point
  to the OCaml rana.
- Startup (about 180 ms against a few ms for the OCaml rana) and bundle size (35 to 39 MB): native-image later.
