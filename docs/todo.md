# Later work

## Regex: reusable compiled patterns (decided after stage 2, answer to P3; done in stage 5)

- Standard extensions are exempt from "a fresh state for each call": they may keep state as long
  as the results do not change. (The reference would gain one sentence saying so.)
- Done: `stdext/regex.wasm` is Rana's own build (the OCaml version's source plus `new_pattern`,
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
  the OCaml rana 0.11.1 and its reference do the same; done: f05_spec_effect_decl passes with the cases of
  0.11.1). The accessors of a type are also listed in the order their fields first appear (0.11.1).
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

- Decided (P11, P12): 0.12.0 is the switch. The content of the Ranuncula repository is replaced with this one and
  v0.12.0 is released from there, so the playground keeps fetching from the same place; v0.12.0-rc.1 tries the
  release flow here first.
- Done: MPL-2.0 (LICENSE, as the OCaml rana 0.11.1), with THIRD-PARTY-NOTICES.txt in every bundle and next to the
  browser files.
- Done: the differences of the OCaml rana 0.11.1 (6e701c9, its last release) are taken in (tests/UPSTREAM.md).
- Done: the tests of the OCaml repository (tests/cases, the harnesses of cli, lsp and adversarial,
  browser/test) are kept here (tests/UPSTREAM.md); the submodule is gone.
- macOS bundles are not signed or notarized: a bundle downloaded with a browser is quarantined
  (`xattr -dr com.apple.quarantine`), one fetched with curl is not. flake.nix is untested on macOS.
- The browser build needs WasmGC, tail calls, exnref and js-string builtins (README.md: Chrome 137, Firefox 134,
  Safari 26.2, Node.js 24.15); the OCaml build needs fewer. Check them against the browsers the playground
  supports.
- Done (v0.12.0-rc.1): the release has the three bundles, the four browser files (regex.wasm is left out from 0.12.0), LICENSE and
  THIRD-PARTY-NOTICES.txt, as a pre-release. The playground's scripts/fetch-rana.mjs fetches the browser files
  with the repository name changed (and ranaVersion in public/rana-config.json); its verify-rana gives the same
  results as with the OCaml rana 0.11.1: 33 ok, and 4 examples fail on both because they use names removed in
  0.11 (List.filter, List.length, Set.to-list, Random.int with one argument); the playground has fixed them since.
- Done: taken in from the OCaml repository: the VS Code extension (editors/vscode), .gitattributes, .envrc,
  docs/errors.md (now made from docs/messages.tsv by tools/gen_messages.py, which checks the table against the
  Scala sources; CI runs it), docs/stdlib-list.md, docs/draft/, the random tests. README.md and
  docs/implementation.md are written again for this implementation.
- Left in the tag v0.11.1 only: the OCaml sources and build (src/, bin/, dune-project, rana.opam, the dune
  test drivers, browser/build.sh, rana_web.ml, browser/vendor/zarith, wasmhost/, tools/embed.ml), the OCaml
  workflow browser.yml (ci.yml replaces it) and the OCaml flake.nix.
- The switch: master of the Ranuncula repository is merged with this main by `-s ours` plus `read-tree`, so
  both histories are kept and the tree is this one (tried in a clone; the user does it). Then v0.12.0 is
  tagged there (docs/reference.typ is the 0.12 reference and the version is 0.12.0 here; the 0.11 reference
  is in docs/draft/). This repository is archived after.
- Site install instructions still point to the OCaml rana.
- Startup (about 180 ms against a few ms for the OCaml rana) and bundle size (35 to 39 MB): native-image later.

## Size of the browser body (code-*.wasm)

Measured after 0.12.0-rc.1, the body was 3,119,931 bytes (1,063,795 with gzip -9). The OCaml rana 0.11.1 had a
body of 590,261 bytes and fetched the regex extension as a separate file (regex.wasm, 1,063,033 bytes); here the
extension is inside the body, so the release has no regex.wasm. Without the extension the body would be about
1.69 MB, about 2.9 times the OCaml body.

What it held (sections of the wasm module):
- String constants: 1,706,179 bytes. With `importedStringConstants`, every string literal is the name of an
  import, so the literals are stored in the import section as UTF-8.
  - stdext/regex.wasm as base64 (`StdextRegex`): 1,429,952 bytes, 46% of the body.
  - the checked prelude snapshot as base64 (`PreludeSnap`): 118,900 bytes.
  - the prelude source (`PreludeSource`): 29,639 bytes. It is kept: the snapshot is checked against it, and
    `rana doc --prelude` and the positions of prelude diagnostics use it.
  - the Unicode tables of `text/Grapheme.scala`: about 16,700 bytes.
  - every other literal (messages, names): about 76,500 bytes in 3,250 strings.
- Code: 1,046,174 bytes (34%).
- Types 191,731, globals 134,555, function declarations 24,953, data 13,080, element segments 3,153.

Done for 0.12.0 (P19), measured with bench/*.rncl (bench/regexbig.rncl is new: find-all, replace and split
on a 256 KB text, and 300 distinct patterns), medians of 9 runs taken in turn:
- stdext/regex.wasm is built with `strip = true`: 941,648 bytes instead of 1,072,463, the same code. Matching
  speed is unchanged (JVM, regexbig run 20 times in one process: 138.0 ms before, 137.9 ms after).
  `opt-level = "z"` would give 876,974 bytes but made the same run 167.0 ms (21% slower), so it stays "s".
- tools/dist-browser.sh passes the body through `wasm-opt -O1` (binaryen 132; CI installs it from npm, the
  flake takes nixpkgs' binaryen). In Node.js 26 (in-process times): hello 64.0 to 45.8 ms, fib25 186.5 to
  161.6 ms, regex2k 121.2 to 100.2 ms, resume100k 395.2 to 357.4 ms; sum1m (1021.0 / 1031.2 ms) and regexbig
  run 10 times (81.4 / 81.9 ms) unchanged. `-O2`, `-O3` and `-Os` are 4 to 5% smaller than `-O1` but made
  sum1m about 15% slower, so the body uses `-O1`.
- The body is now 2,735,975 bytes (3,119,931 before).

Ways left to make it smaller:
- The regex extension, still the largest part (base64 of 941,648 bytes):
  - drop the regex crate's `perf` feature: about 615 KB (with "z"). Matching gets slower; measure it first;
  - keep the bytes in a form cheaper than base64 (4/3 of the bytes), or compress them and decompress at
    start (`DecompressionStream` is asynchronous, so it has to happen before the first synchronous call);
  - or fetch it as a separate file again, as the OCaml release did. That changes what the playground fetches
    and needs an asynchronous load before the first `run`, so it is a change of the contract with the
    playground.
- The code: look at which Scala and Java library classes pull in the most code (from the source map).
- Transfer size depends on the server's compression.
