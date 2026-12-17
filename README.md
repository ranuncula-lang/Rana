# rana-scala

A prototype of Rana, the implementation of the Ranuncula language, in Scala 3 (topic A73).
One code base builds for the JVM and for the browser (Scala.js, WebAssembly with WasmGC).
It covers a subset of Ranuncula 0.10: numbers (exact rationals), text, bindings, lambdas, `case`,
lists, self-referring values, `do`, and effects with `handle` and `resume`. There is no type checker yet.

## Layout

- `rana/shared` — everything that does not depend on the environment:
  - `syntax` — lexer and parser (surface syntax tree; type annotations are kept)
  - `core` — desugaring into the core language and name resolution
  - `check` — the type checking stage (a pass-through for now)
  - `ir` — intermediate code: variables as (frame, slot), patterns as Switch/IfLit chains
  - `eval` — the machine (its own stack; call-by-need), values, numbers, built-ins
  - `src/main/rncl/prelude.rncl` — the prelude, written in Ranuncula
- `rana/jvm`, `rana/js` — `rana.platform.Platform` for each environment (output, big integers,
  grapheme clusters, HTTP, wasm extensions) and the entry points. Shared code reaches the
  environment only through this object.

## Building and running

    sbt ranaJVM/compile ranaJS/fullLinkJS
    sbt "export ranaJVM/Runtime/fullClasspath" | tail -1 > rana/jvm/target/classpath.txt
    tools/rana-jvm run tests/programs/07-effect-ask.rncl
    node tools/rana-node.mjs tests/programs/07-effect-ask.rncl   # Node.js 24 or later (js-string builtins)

`tools/dist-jvm.sh` builds `dist/jvm` (jars and launcher, with a JDK AOT cache) and
`dist/jvm-jlink` (the same with a runtime made by jlink).

## Tests and measurements

- `tools/test-programs.sh` — `tests/programs/*.rncl` on the JVM and on Node.js; the expected
  output was made with the OCaml rana 0.10.0.
- `tools/test-async-chrome.mjs` — the same programs, the fetch test and GraphemeBreakTest in Chromium (Playwright).
- `tools/test-async-node.mjs` — operations that finish later (fetch, timers) in the browser build.
- `tools/grapheme-node.mjs`, `rana.PlatformCheck graphemes|regex|https` — checks of the platform layers.
- `tools/bench.py` with `bench/*.rncl` — timings.

## Not yet

Type checking (per-type implementations are chosen at run time; `pure` is the one of `Eff`),
most of the standard library, `-e` and the REPL, diagnostic numbers, `!` fields, back list patterns,
namespace aliases, the self-reference rule of A35, memory limits.
