# rana-scala

A prototype of Rana, the implementation of the Ranuncula language, in Scala 3 (topic A73).
One code base builds for the JVM and for the browser (Scala.js, WebAssembly with WasmGC).
The syntax follows Ranuncula 0.11 in full (the lexer, parser and desugaring are ports of the OCaml
rana 0.11.0): namespaces, type definitions with `!` fields, all patterns, `do`, `handle`,
`#record`/`#copy`, `project` blocks with `libs`, text embedding. The type checker is a port of the
OCaml checker.ml (Hindley-Milner with levels, per-type implementations chosen by type, effect rows,
exhaustiveness). Wasm extensions (`extern`) and the standard regex extension run on Chicory (JVM) or
the host's WebAssembly (browser). Diagnostics carry the same codes and layout as the OCaml rana.
The prelude, `rana/shared/src/main/rncl/prelude.rncl`, is the OCaml rana's `src/prelude.rncl` (0.11.1).

## Layout

- `rana/shared` — everything that does not depend on the environment:
  - `syntax` — lexer, number literals, parser (surface syntax tree)
  - `front` — desugaring into the front core (`Desugar`, ported from desugar.ml)
  - `check` — the type checker (`Checker`, ported from checker.ml); it emits the core language
  - `core` — the core language, and the passing-format types of `extern`
  - `ir` — the simplifier on core (`Opt`: inlining, beta reduction, let floating, known-constructor
    match, case of case) and intermediate code: variables as (frame, slot), patterns as Switch/IfLit
    chains; globals are compiled when first evaluated
  - `eval` — the machine (its own stack; call-by-need), values, numbers, collections, built-ins,
    `Extern` (the passing format, module loading, the Regex built-ins)
  - `text` — grapheme clusters, text functions, paths and globs, the xoshiro generator
  - `tools` — the REPL and `-e`, `rana fmt`, `rana doc` (ports of the OCaml rana's bin/)
- `check/Snapshot` — the checked prelude (desugar and checker state, types, simplified core) as bytes.
  The build writes it with `rana.GenPrelude` (resource `/rana/prelude.snap`; the browser build embeds
  it as base64) and a run only reads it.
- `stdext` — the standard regex extension: the OCaml rana's `stdext/regex` plus functions that compile
  a pattern once and match by its number (a `Regex` value keeps the number). `stdext/build.sh`
  rebuilds `stdext/regex.wasm`; the JVM build also saves Chicory's translation of it
  (`rana.GenRegexCache`, resource `/rana/stdext-regex.chicory`).
- `rana/jvm/src/main/java/rana/platform/wasi` — WASI 0.1 (preview1) for extensions: Chicory's implementation
  (Apache License 2.0, from com.dylibso.chicory:wasi 1.7.5), changed so that paths are resolved as wasmtime
  resolves them (no absolute paths, `..` and symbolic links stay inside the preopened folder), renames work on
  the default file system, and links hold the path as given.
- `rana/jvm`, `rana/js` — `rana.platform.Platform` for each environment (output, big integers,
  grapheme clusters, HTTP, wasm extensions) and the entry points. Shared code reaches the
  environment only through this object. `rana/jvm` also holds the command line (`Main`, a port of
  bin/rana.ml) and the language server (`Lsp`, a port of bin/lsp.ml).

## Building and running

    sbt ranaJVM/compile ranaJS/fullLinkJS
    sbt -batch -no-colors "export ranaJVM/Runtime/fullClasspath" | grep -v '^\[' | grep '\.jar' | tail -1 > rana/jvm/target/classpath.txt
    tools/rana-jvm run tests/programs/07-effect-ask.rncl
    tools/rana-jvm run tests/projects/app          # a project folder
    tools/rana-jvm run FILE.rncl ARG...            # arguments for Io.args
    tools/rana-jvm check FILE.rncl                 # the types of the definitions
    tools/rana-jvm test FILE.rncl                  # the definitions of type Test
    tools/rana-jvm -e '+ 1 2'                      # an expression or definitions
    tools/rana-jvm repl                            # the REPL
    tools/rana-jvm fmt FILE.rncl                   # the formatter (--check, or standard input)
    tools/rana-jvm doc FILE.rncl                   # Markdown from the `;;;` comments (--prelude)
    tools/rana-jvm lsp                             # the language server (standard input and output)
    node tools/rana-node.mjs tests/programs/07-effect-ask.rncl   # Node.js 24.15 or later (see below)

The browser build is used through `web/rana.js`, an ES module with the contract of the OCaml rana's
`browser/rana.js` (the playground's): the default export has `run`, `check`, `test`, `tokenize`,
`version` and `languageVersion`; diagnostics are `{ severity, message, from, to, code }` with UTF-16
positions. `tools/dist-browser.sh` lays it out as the OCaml rana's release does, so that the playground fetches
it unchanged: `rana.js`, `rana_web.js` (the Scala.js output with its loader), `code-<hash>.wasm` and
`regex.wasm`, in one folder (`dist/browser`).

The browser build uses these WebAssembly features: garbage collection (WasmGC), tail calls, exception handling
with exnref (`try_table`), and JS string builtins (`wasm:js-string` with imported string constants). There is no
fallback for an engine that lacks one of them: the module does not load. The first versions that have all four,
from the feature table of webassembly.org (`features.json` of WebAssembly/website):

- Chrome 137 (and browsers built on the same Chromium: WasmGC 119, tail calls 112, exnref 137, string
  builtins 130)
- Firefox 134 (WasmGC 120, tail calls 121, exnref 131, string builtins 134)
- Safari 26.2 (WasmGC 18.2, tail calls 18.2, exnref 18.4, string builtins 26.2)
- Node.js 24.15 (checked here: 24.0 stops with "Invalid opcode 0x1f (enable with --experimental-wasm-exnref)",
  24.15 and 26 run it without flags; the table lists string builtins behind a flag for Node.js, which these
  versions do not need)

The tests run on Node.js 26 and on the Chromium of Playwright (`tools/test-async-chrome.mjs`); Firefox and
Safari have not been tried.

## Distribution

- `tools/dist-jvm.sh --release` builds the bundle for the machine it runs on and packs it as
  `dist/rana-<version>-<os>-<arch>.tar.gz` (`linux-x86_64`, `linux-aarch64`, `macos-aarch64`): `bin/rana`,
  the jars, a runtime made by jlink (about 60 MB) and a JDK AOT cache (startup about 180 ms instead of 380 ms).
  Unpack it anywhere and put `bin/rana` on the `PATH` (a symbolic link to it works). The AOT cache needs the
  files' modification times, which tar keeps; when it does not fit, Rana starts without it.
  `--bundle` leaves the folder unpacked; without an option the script builds `dist/jvm` (with the installed
  JDK) and `dist/jvm-jlink` for measurements.
- `nix build` (flake.nix) builds the same bundle; `nix build .#browser` the browser files; `nix develop` gives
  JDK 25, sbt, Node.js 24 and Python. The dependencies are fetched by a fixed-output derivation
  (sbt-derivation): when `build.sbt` or the sbt plugins change, set `depsSha256` to the hash that the next
  `nix build` prints.
- `.github/workflows/ci.yml` runs the tests on every push. On a tag `v<version>` (it must be the version in
  `Driver.scala`) it also builds the three bundles on their own runners, checks each one unpacked elsewhere
  (the AOT cache must load; tests/programs, and on Linux tests/wasi), and attaches them with the four browser
  files to the GitHub release of the tag. `workflow_dispatch` builds the bundles without a release.
- `rana --version` prints `rana 0.12.0-rc.1 (Ranuncula 0.12 Beta)`, in the form of the OCaml rana (`rana 0.11.1
  (Ranuncula 0.11 Beta)`); a pre-release keeps its `-rc.N`, and `spec` is compared with its Major.Patch.
  A tag with a pre-release part (`v0.12.0-rc.1`) makes a GitHub pre-release.

## Tests and measurements

- `tools/test-programs.sh` — `tests/programs/*.rncl` on the JVM and on Node.js; the expected
  output was made with the OCaml rana 0.11.0.
- `tools/test-cases.sh [PREFIX]` — the cases of the OCaml rana 0.11.1 (`tests/cases`) and this
  implementation's own (`tests/scala-cases`, 19). The exit code is 0 when every failing case is listed in
  `tests/known-failures.txt` (suite, name, reason; checked by `tools/known-failures.sh`, also for cli, lsp,
  adversarial and browser); none is listed now. No expected result holds a version: the tests write
  `{VERSION}` (rana's version, 0.12.0-rc.1) and `{LANGUAGE_VERSION}` (Major.Minor, 0.12), which `rana.CaseRunner`,
  `rana.FmtTest`, `browser/test/version.mjs` and `tools/test-ocaml-tools.sh` fill in from `Driver.version`; a
  `spec` that must differ from the running Rana is 0.1. All 987 pass.
  The tests taken from the OCaml rana, with their expected results, are listed in `tests/UPSTREAM.md`.
- `tools/test-ocaml-tools.sh [cli|lsp|adversarial]` — the OCaml rana's harnesses `tests/cli_test.ml`,
  `tests/lsp_test.ml` and `tests/adversarial_test.ml`, compiled as they are with OCaml (ocamlfind and
  the unix library) and run against `tools/rana-jvm`. All pass: 170, 56 and 20.
- `tools/test-browser.sh` — the OCaml rana's browser tests (`browser/test/*.mjs`) on Node.js against
  `web/rana.js`: the cases through run, check and test (969 of 969, 13 skipped as in the OCaml
  build), large inputs, tokenize, exit codes, the diagnostics contract and the appendix sample.
- `tools/test-ocaml-lib.sh [fmt|large|tokenize|internal]` — ports of the OCaml tests that call its library
  directly: `tests/fmt_test.ml` (`rana.FmtTest`, 1854 of 1854, the same count as the OCaml rana),
  `tests/large_test.ml` and `tests/tokenize_test.ml` (`rana.LibTests`). `internal` checks the
  prelude snapshot and that `tests/programs` give the same output with and without the snapshot and
  the simplifier.
- `rana.CaseRunner DIR` — cases in the format of the OCaml `tests/cases` (`;; expect:`, `;; error:`,
  `;; out:`, `;; warning:` …):
  `(cd tests && java -Xss64m -cp $(cat ../rana/jvm/target/classpath.txt) rana.CaseRunner cases)`
- `tools/test-wasi.sh` — WASI 0.1: `tests/wasi/*.rncl` call a test extension that uses files, folders, links,
  clocks, random numbers, standard input and output and proc_exit; the output is compared with the OCaml rana's
  (wasmtime), recorded in `tests/wasi/expected` (`RANA_OCAML=path` records it again).
- `tools/test-platform.sh` — `Io.glob` and `Io.list-dir` with names that are not valid UTF-8, and the
  locale passed on by the launcher, under several `LC_ALL` settings, against output recorded from the OCaml rana.
- `tools/test-async-chrome.mjs` — the same programs, the fetch test and GraphemeBreakTest in Chromium
  (Playwright), and the contract of `web/rana.js` in a Worker.
- `tools/test-async-node.mjs` — operations that finish later (fetch, timers) in the browser build.
- `tools/grapheme-node.mjs`, `rana.PlatformCheck graphemes|regex|https` — checks of the platform layers.
- `tools/bench.py` with `bench/*.rncl` — timings; `RANA_REPEAT=n` runs a program n times in one
  process and reports the last run (warm timings).
- Environment variables for development: `RANA_PHASES=1` prints the time of each phase to standard
  error; `RANA_NO_OPT=1` turns the simplifier off; `RANA_NO_SNAPSHOT=1` checks the prelude on every
  load instead of reading the snapshot.

## Not yet

See `docs/todo.md`.

## License

Ranuncula and Rana are licensed under the Mozilla Public License 2.0 (MPL-2.0). See [LICENSE](LICENSE). The software that its bundles and its
browser build contain (Scala, Chicory, ASM, the OpenJDK runtime, Scala.js, Rust's regex crates, the Unicode
data) is listed with its licenses in `THIRD-PARTY-NOTICES.txt`; both files are in every bundle and next to
the browser files.
