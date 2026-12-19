# rana-scala

A prototype of Rana, the implementation of the Ranuncula language, in Scala 3 (topic A73).
One code base builds for the JVM and for the browser (Scala.js, WebAssembly with WasmGC).
The syntax follows Ranuncula 0.11 in full (the lexer, parser and desugaring are ports of the OCaml
rana 0.11.0): namespaces, type definitions with `!` fields, all patterns, `do`, `handle`,
`#record`/`#copy`, `project` blocks with `libs`, text embedding. The type checker is a port of the
OCaml checker.ml (Hindley-Milner with levels, per-type implementations chosen by type, effect rows,
exhaustiveness). Wasm extensions (`extern`) and the standard regex extension run on Chicory (JVM) or
the host's WebAssembly (browser). Diagnostics carry the same codes and layout as the OCaml rana.
The prelude is the OCaml rana's `src/prelude.rncl`, taken from the `ranuncula` submodule.

## Layout

- `rana/shared` — everything that does not depend on the environment:
  - `syntax` — lexer, number literals, parser (surface syntax tree)
  - `front` — desugaring into the front core (`Desugar`, ported from desugar.ml)
  - `check` — the type checker (`Checker`, ported from checker.ml); it emits the core language
  - `core` — the core language, and the passing-format types of `extern`
  - `ir` — intermediate code: variables as (frame, slot), patterns as Switch/IfLit chains
  - `eval` — the machine (its own stack; call-by-need), values, numbers, collections, built-ins,
    `Extern` (the passing format, module loading, the Regex built-ins)
  - `text` — grapheme clusters, text functions, paths and globs, the xoshiro generator
- `rana/jvm`, `rana/js` — `rana.platform.Platform` for each environment (output, big integers,
  grapheme clusters, HTTP, wasm extensions) and the entry points. Shared code reaches the
  environment only through this object.

## Building and running

    sbt ranaJVM/compile ranaJS/fullLinkJS
    sbt "export ranaJVM/Runtime/fullClasspath" | tail -1 > rana/jvm/target/classpath.txt
    tools/rana-jvm run tests/programs/07-effect-ask.rncl
    tools/rana-jvm run tests/projects/app          # a project folder
    tools/rana-jvm run FILE.rncl ARG...            # arguments for Io.args
    tools/rana-jvm check FILE.rncl                 # the types of the definitions
    tools/rana-jvm test FILE.rncl                  # the definitions of type Test
    node tools/rana-node.mjs tests/programs/07-effect-ask.rncl   # Node.js 24 or later (js-string builtins)

`tools/dist-jvm.sh` builds `dist/jvm` (jars and launcher, with a JDK AOT cache) and
`dist/jvm-jlink` (the same with a runtime made by jlink).

## Tests and measurements

- `tools/test-programs.sh` — `tests/programs/*.rncl` on the JVM and on Node.js; the expected
  output was made with the OCaml rana 0.11.0.
- `tools/test-cases.sh [PREFIX]` — the cases of the OCaml rana, from the `ranuncula` submodule
  (ranuncula-lang/Ranuncula, pinned at the commit of Ranuncula 0.11 / rana 0.11.0; its
  `docs/reference.typ` is the authority). After cloning: `git submodule update --init`.
  981 of the 982 cases pass on the JVM (see `docs/todo.md` for the one left).
- `rana.CaseRunner DIR` — cases in the format of the OCaml `tests/cases` (`;; expect:`, `;; error:`,
  `;; out:`, `;; warning:` …):
  `java -Xss64m -cp $(cat rana/jvm/target/classpath.txt) rana.CaseRunner tests/cases`
- `tools/test-async-chrome.mjs` — the same programs, the fetch test and GraphemeBreakTest in Chromium (Playwright).
- `tools/test-async-node.mjs` — operations that finish later (fetch, timers) in the browser build.
- `tools/grapheme-node.mjs`, `rana.PlatformCheck graphemes|regex|https` — checks of the platform layers.
- `tools/bench.py` with `bench/*.rncl` — timings.

## Not yet

See `docs/todo.md`. Also: `-e`, the REPL, `fmt`, `doc`, `lsp`, memory limits (`--max-memory`).
