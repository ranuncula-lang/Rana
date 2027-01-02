# Development Guide

This document covers building Rana from source, repository layout, distribution, test suites, WebAssembly extensions, implementation-defined details, and internal built-in functions. For a guided tour of the compiler and runtime internals, see [docs/implementation.md](implementation.md).

## Contents

- [Layout](#layout)
- [Building](#building)
- [Distribution](#distribution)
- [Tests and measurements](#tests-and-measurements)
- [Wasm extensions](#wasm-extensions)
- [Items the specification leaves to Rana](#items-the-specification-leaves-to-rana)
- [Questions to the specification](#questions-to-the-specification)
- [Out of scope or not supported](#out-of-scope-or-not-supported)
- [Built-in functions (private API)](#built-in-functions-private-api)

## Layout

- `rana/shared` — everything that does not depend on the environment:
  - `syntax` — lexer, number literals, parser (surface syntax tree)
  - `front` — desugaring into the front core (`Desugar`, ported from `desugar.ml`)
  - `check` — the type checker (`Checker`, ported from `checker.ml`); it emits the core language
  - `core` — the core language, and the passing-format types of `extern`
  - `ir` — the simplifier on core (`Opt`: inlining, beta reduction, let floating, known-constructor match, case of case) and intermediate code: variables as `(frame, slot)`, patterns as `Switch`/`IfLit` chains; globals are compiled when first evaluated
  - `eval` — the machine (its own stack; call-by-need), values, numbers, collections, built-ins, `Extern` (the passing format, module loading, the Regex built-ins)
  - `text` — grapheme clusters, text functions, paths and globs, the xoshiro generator
  - `tools` — the REPL and `-e`, `rana fmt`, `rana doc` (ports of the OCaml rana's `bin/`)
  - `Server` — a server's entry: the instances `rana serve` and a Worker run, and the bundle of a Worker (`Snapshot.writeProgram`); `eval/HttpHost` — `Http.send` done by the host
- `check/Snapshot` — the checked prelude (desugar and checker state, types, simplified core) as bytes. The build writes it with `rana.GenPrelude` (resource `/rana/prelude.snap`; the browser build embeds it as base64) and a run only reads it.
- `stdext` — the standard regex extension: the OCaml rana's `stdext/regex` plus functions that compile a pattern once and match by its number (a `Regex` value keeps the number). `stdext/build.sh` rebuilds `stdext/regex.wasm`; the JVM build also translates it into JVM classes put in the jar (`rana.GenRegexClasses`, `rana.stdext.RegexMachine`), which the JVM and the native version both use.
- `rana/jvm/src/main/java/rana/platform/wasi` — WASI 0.1 (preview1) for extensions: Chicory's implementation (Apache License 2.0, from `com.dylibso.chicory:wasi` 1.7.5), changed so that paths are resolved as wasmtime resolves them (no absolute paths, `..` and symbolic links stay inside the preopened folder). `Folders` walks a path one name at a time from an open folder, and `Posix` calls the C library for it (`java.lang.foreign`, hence `--enable-native-access` in the launchers; its signatures are also in the reachability metadata). Renames work on the default file system, and links hold the path as given.
- `rana/jvm`, `rana/js` — `rana.platform.Platform` for each environment (output, big integers, grapheme clusters, HTTP, wasm extensions) and the entry points. Shared code reaches the environment only through this object. `rana/jvm` also holds the command line (`Main`, a port of `bin/rana.ml`), `rana serve` and `rana bundle` (`Serve`) and the language server (`Lsp`, a port of `bin/lsp.ml`).
- `web/rana.js` — the ES module of the browser version; `web/worker-host.mjs` — the helpers of a Worker, which `tools/dist-workers.mjs` puts with the body and the Scala.js output into the Worker runtime.
- `editors/vscode/` — a minimal VS Code extension using `rana lsp`.
- `docs/` — the reference ([reference.typ](reference.typ)), the tutorial ([tutorial.md](tutorial.md)), the list of codes ([errors.md](errors.md), from [messages.tsv](messages.tsv)), the standard library ([stdlib-list.md](stdlib-list.md)), the tour of the implementation ([implementation.md](implementation.md)), the records of earlier specifications ([draft/](draft/)) and the work left ([todo.md](todo.md)).
- `tests/` — the tests (below); `examples/` — the examples of the README and the appendix sample.
- `tools/` — building, distribution and test scripts, `gen_messages.py` and `gen_unicode.py`.

## Building

```bash
sbt ranaJVM/compile ranaJS/fullLinkJS
sbt -batch -no-colors "export ranaJVM/Runtime/fullClasspath" | grep -v '^\[' | grep '\.jar' | tail -1 > rana/jvm/target/classpath.txt
```

Running subcommands from the build output:

```bash
tools/rana-jvm run tests/programs/07-effect-ask.rana
tools/rana-jvm run tests/projects/app          # a project folder
tools/rana-jvm run FILE.rana ARG...            # arguments for Io.args
tools/rana-jvm check FILE.rana                 # the types of the definitions
tools/rana-jvm test FILE.rana                  # the definitions of type Test
tools/rana-jvm -e '+ 1 2'                      # an expression or definitions
tools/rana-jvm repl                            # the REPL
tools/rana-jvm fmt FILE.rana                   # the formatter (--check, or standard input)
tools/rana-jvm doc FILE.rana                   # Markdown from the `;;;` comments (--prelude)
tools/rana-jvm lsp                             # the language server (standard input and output)
node tools/rana-node.mjs tests/programs/07-effect-ask.rana   # Node.js 24.15 or later (see Browser version in README)
```

## Distribution

From 0.16.3 a release has two bundles for each of `linux-x86_64`, `linux-aarch64` and `macos-aarch64`: the native version, the standard `rana`, and the JVM version. Each is built on the machine it is for.

- `tools/dist-native.sh --release` builds the native version with GraalVM Native Image (GraalVM Community Edition 25.6.5.1, for JDK 25.0.5.1, the version of nixpkgs in `flake.lock`, which CI also uses: `GRAALVM_HOME`, or `native-image` on the `PATH`) and packs it as `dist/rana-<version>-<os>-<arch>.tar.gz`: `bin/rana` (one executable, about 42 MB; the bundle is about 18 MB packed; the checked prelude and the standard regex extension are inside it), the Worker runtime (`lib/workers`, made by `node tools/dist-workers.mjs` after the browser build), the licenses of what Native Image compiled into it (`legal/`), `LICENSE` and `THIRD-PARTY-NOTICES.txt`. rana finds `lib/` beside the folder of the executable, following symbolic links, so the folder can be unpacked anywhere and `bin/rana` linked from the `PATH`. `--bundle` leaves the folder unpacked; without an option the script builds `dist/native`. `RANA_NATIVE_OPTS` adds options (`-Ob` builds faster for testing).
  - The reachability metadata (reflection, resources, the provider of the HTTP server) is `rana/jvm/src/main/resources/META-INF/native-image/org.ranuncula/rana/reachability-metadata.json`. It was collected by running the tests on the JVM with `-agentlib:native-image-agent=config-output-dir=DIR/{pid}` (a `java` on the `PATH` that adds the option) and merging the folders with `native-image-configure generate --input-dir=... --output-dir=...`; the classes that Chicory makes while it runs (`com.dylibso.chicory.$gen`) are left out. Collect it again when a change reaches reflection or resources (a new library, a new resource); the comparison below finds what is missing.
  - A native image cannot define classes while it runs, so it interprets `extern` modules with Chicory's interpreter (`ChicoryInstance` with `compiled = false`, from `Platform.isNative`), where the JVM version translates them into JVM bytecode. The standard regex extension is translated into JVM classes when Rana is built (`rana.GenRegexClasses` writes `rana.stdext.RegexMachine` and the classes it needs into the jar), and both versions make its machine from those classes.
  - The options of `native-image` and why (see the script): `-O2`, `-march=compatibility` (any processor of the architecture), `-R:StackSize=4m` (the threads rana starts, as `-Xss4m`; the main thread has the stack the system gives, `ulimit -s`), `-R:MaximumHeapSizePercent=25` (the heap may grow to a quarter of the memory, as the JVM's default, so that Rana's limit or `R0001` stops a program before a container's limit kills it), `-H:-ParseRuntimeOptions` (the arguments reach the program as they are; the executable would otherwise take `-D...` and `-XX:...`). The character set of file names is fixed when the image is built, from the build's locale: the script builds under `LC_ALL=C.UTF-8` on Linux, so file names and the environment are UTF-8 under any locale, as the JVM version's launcher does at run time. rana ignores `SIGPIPE` in a native image, as the JVM does, so a broken pipe ends the run with exit code 3.
  - The native version starts in about 5 ms (the JVM version about 0.2 s). It computes more slowly than the JVM version once the JIT has warmed up: `fib 32` takes about 1.18 s (JVM 1.14 s) and inserting 200,000 keys into a Map about 1.43 s (JVM 1.11 s), mostly in the garbage collector; `extern` calls are interpreted (2,000 calls of `tests/serve/ext_pure.wasm`: 1.15 s, JVM 0.94 s); the standard regex extension is faster (`bench/regexbig.rana`: 0.47 s, JVM 1.42 s). Measured on x86_64 with 4 cores (`bench/fib32.rana`, `bench/map200k.rana`), both versions in the same run.
  - It needs about 32 GB of address space to start (Native Image reserves the address space of its heap): under `ulimit -v` below that it stops with `Failed to create the main Isolate`, where the JVM version can run with a smaller heap (`tools/rana-jvm` sets one under such a limit; the adversarial test B4 checks it).
- `tools/dist-jvm.sh --release` builds the JVM version and packs it as `dist/rana-<version>-<os>-<arch>-jvm.tar.gz`: `bin/rana`, the jars, the Worker runtime, a runtime made by jlink (with `jdk.httpserver` for `rana serve`; about 60 MB) and a JDK AOT cache (startup about 180 ms instead of 380 ms). The AOT cache needs the files' modification times, which tar keeps; when it does not fit, Rana starts without it. `--bundle` leaves the folder unpacked; without an option the script builds `dist/jvm` (with the installed JDK) and `dist/jvm-jlink` for measurements.
- `python3 tools/compare_builds.py RANA_A RANA_B` runs every case of `tests/cases` and `tests/scala-cases` and every program of `tests/programs` with two rana commands (as `rana.CaseRunner` runs them: `run`, `check` or `test`, with their standard input and arguments) and lists those whose output, standard error or exit code differ. Between the native and the JVM version of 0.16.3 none differ (1,075 cases and programs).
- `nix build` (`flake.nix`) builds the native version (`packages.rana`, the default, with `graalvmPackages.graalvm-ce` of nixpkgs); `nix build .#rana-jvm` the JVM version; `nix build .#browser` the browser files; `nix develop` gives JDK 25, sbt, Node.js 24, binaryen and Python, and sets `GRAALVM_HOME` for `tools/dist-native.sh`. The dependencies are fetched by a fixed-output derivation (`sbt-derivation`): when `build.sbt` or the sbt plugins change, set `depsSha256` to the hash that the next `nix build` prints.
- `.github/workflows/ci.yml` runs the tests on every push. On a tag `v<version>` (it must match the version in `Driver.scala`) it also builds the bundles on their own runners: the JVM version with Temurin, then the native version with GraalVM (the version of nixpkgs, downloaded from GraalVM's releases and checked against nixpkgs' hashes). It checks each one unpacked elsewhere: the AOT cache must load (JVM version); `tests/programs`, on Linux `tests/wasi`, the Http and serve tests, and a Worker bundle for both. The Worker runtime comes from the test job. It attaches the six bundles and the four browser files to the GitHub release of the tag. `workflow_dispatch` builds the bundles without a release.

## Tests and measurements

- `python3 tools/gen_messages.py --check` — checks the codes and texts of [docs/messages.tsv](messages.tsv) against the sources, and that [docs/errors.md](errors.md) is up to date.
- `tools/test-programs.sh` — `tests/programs/*.rana` on the JVM and on Node.js; the expected output was made with the OCaml rana 0.11.0.
- `tools/test-cases.sh [PREFIX]` — the cases of the OCaml rana 0.11.1 (`tests/cases`) and this implementation's own (`tests/scala-cases`). The exit code is 0 when every failing case is listed in [tests/known-failures.txt](../tests/known-failures.txt) (suite, name, reason; checked by `tools/known-failures.sh`, also for cli, lsp, adversarial and browser); none is listed now. No expected result holds a version: the tests write `{VERSION}` (rana's version) and `{LANGUAGE_VERSION}` (Major.Minor), which `rana.CaseRunner`, `rana.FmtTest`, `browser/test/version.mjs` and `tools/test-ocaml-tools.sh` fill in from `Driver.version`; a `spec` that must differ from the running Rana is `0.1`. The tests taken from the OCaml rana, with their expected results, are listed in [tests/UPSTREAM.md](../tests/UPSTREAM.md).
- `tools/test-ocaml-tools.sh [cli|lsp|adversarial]` — the OCaml rana's harnesses `tests/cli_test.ml`, `tests/lsp_test.ml` and `tests/adversarial_test.ml`, compiled as they are with OCaml (`ocamlfind` and the `unix` library) and run against `tools/rana-jvm` (`cli_test.ml` also checks the exit code of a `Fail` left at the entry and the REPL going on after one, A78).
- `tools/test-browser.sh` — the OCaml rana's browser tests (`browser/test/*.mjs`) on Node.js against `web/rana.js`: the cases through `run`, `check` and `test`, large inputs, `tokenize`, exit codes, the diagnostics contract and the appendix sample.
- `tools/test-ocaml-lib.sh [fmt|large|tokenize|random|internal]` — ports of the OCaml tests that call its library directly: `tests/fmt_test.ml` (`rana.FmtTest`), `tests/large_test.ml`, `tests/tokenize_test.ml` and `tests/random_test.ml` (`rana.LibTests`). `internal` checks the prelude snapshot and that `tests/programs` give the same output with and without the snapshot and the simplifier.
- `rana.CaseRunner DIR` — cases in the format of the OCaml `tests/cases` (`;; expect:`, `;; error:`, `;; out:`, `;; warning:` ...):
  ```bash
  (cd tests && java -Xss64m -cp $(cat ../rana/jvm/target/classpath.txt) rana.CaseRunner cases)
  ```
- `tools/test-wasi.sh` — WASI 0.1: `tests/wasi/*.rana` call a test extension that uses files, folders, links, clocks, random numbers, standard input and output and `proc_exit`; the output is compared with the OCaml rana's (`wasmtime`), recorded in `tests/wasi/expected` (`RANA_OCAML=path` records it again). Then `tests/wasi/sandbox.py` checks that no path leads out of the folder, also while a folder is replaced by a link.
- `tools/test-platform.sh` — `Io.glob` and `Io.list-dir` with names that are not valid UTF-8, and the locale passed on by the launcher, under several `LC_ALL` settings, against output recorded from the OCaml rana.
- `tools/test-http.sh` — `Http.send` of the command against `tests/http/server.mjs` (statuses, redirects, methods, headers, bodies, a refused connection, a timeout shortened with `RANA_HTTP_TIMEOUT_MS`, a self-signed certificate), compared with `tests/http/client.out`; then the browser build's (`tests/http/browser.mjs`).
- `tools/test-serve.sh` — `rana serve` with `tests/serve/app.rana` (in the time zone `Asia/Tokyo`, so `/offset` gives `540`): the answers to `tests/serve/requests.sh` (`tests/serve/serve.out`), a slow request beside a fast one, 20 requests at once printing 800 lines, 500 and the reasons on standard error, E0574 and E0811.
- `tools/test-workers.sh` — `rana bundle --target workers` under `wrangler dev` (`WRANGLER`, default `npx --yes wrangler@4`): the same requests (`tests/serve/workers.out`, where `Io.utc-offset` is `0`), the log, an `extern` module in the Worker, E0814.
- `tools/test-json-suite.sh` — JSONTestSuite (`test_parsing`, fetched into `target/JSONTestSuite`): the 95 `y_` files are accepted and come back the same after `Json.write` and `Json.parse`, the 188 `n_` files are rejected; of the 35 `i_` files, 9 are accepted.
- `tools/test-node-cases.sh` — the cases of `tests/scala-cases` with `;; out:` lines on the browser build under Node.js, and `Io.utc-offset` of `tests/time/offset.rana` in four time zones. Among the cases, `x_time_calendar.rana` holds 3005 times with what Python's `datetime` gives for them (`tools/gen_time_calendar.py` made it; the tests do not run Python).
- `tools/test-async-chrome.mjs` — the same programs, the fetch test and `GraphemeBreakTest` in Chromium (Playwright), and the contract of `web/rana.js` in a Worker.
- `tools/test-async-node.mjs` — operations that finish later (fetch, timers) in the browser build.
- `tools/grapheme-node.mjs`, `rana.PlatformCheck graphemes|regex|https` — checks of the platform layers.
- `tools/bench.py` with `bench/*.rana` — timings; `RANA_REPEAT=n` runs a program `n` times in one process and reports the last run (warm timings).
- Environment variables for development: `RANA_PHASES=1` prints the time of each phase to standard error; `RANA_NO_OPT=1` turns the simplifier off; `RANA_NO_SNAPSHOT=1` checks the prelude on every load instead of reading the snapshot.

## Wasm extensions

See reference "Extensions". A binding `name: extern "file" "function"` with a type annotation becomes a definition with an internal name; at the type-checking stage the following is checked before it becomes a value of the same form as a built-in function.

- The type is a concrete function type whose arguments and result are only `Num`, `Bytes`, `Float`, `Text` and types defined with `type` (recursive types are represented by making the value-passing type cyclic). `Eff {Io}` (or `Io`) is allowed only as the outermost result.
- The module is loaded (with Chicory on the JVM, with the host's WebAssembly in the browser), and it is checked that the value-passing version (the result of `ranuncula_abi_version : () -> i32`) is `2` (D55; version 2 since 0.23), that the only imports are WASI 0.1 (`wasi_snapshot_preview1`), that the result is `Io` if there are imports, and that the function and `alloc` are exported. The version is read from an instance created just for that purpose (`_initialize` is not called; imports are filled with functions that trap when called). A module that does not export it, or that returns anything other than `2` (including version 1 up to 0.22), is a load-time error (exit code 2). The standard extension `stdext/regex.wasm` and the test extensions (`tests/ext`) export this function too. There is no library for extension authors yet (an extension writes `#[no_mangle] pub extern "C" fn ranuncula_abi_version() -> i32 { 2 }` itself).

Value-passing format (version 2; all numbers little-endian; reference "Value passing format"):

| Type | Format |
|---|---|
| `Num` | 1 sign byte (0 for zero or positive, 1 for negative), the byte count of the numerator's absolute value (u32), the bytes of the numerator's absolute value (least significant first), the byte count of the denominator (u32), the bytes of the denominator (least significant first). Reduced, with denominator 1 or more. For integers the denominator is `01 00 00 00 01` (length 1, value 1) |
| `Bytes` | The byte count (u32) and the bytes as they are |
| `Float` | 8 bytes of IEEE 754 double precision |
| `Text` | The byte count (u32) and the UTF-8 bytes |
| Types defined with `type` | The constructor index (u32) and the values of each field |

If the denominator of a `Num` received from a module is 0, Rana treats it as a result that does not fit the type (a runtime failure); if it is not reduced, Rana reduces it.

Migrating from version 1 (up to 0.22): a function returning `Num` (formerly `Int`) appends the denominator after the numerator, and `ranuncula_abi_version` returns `2`. A function receiving `Num` reads the denominator after the numerator (even a function that accepts only integers should check that the denominator is 1).

A non-function `Io a` type (example: `(Io Num)`) can also be declared; when that `Io` is executed, the function is called with an empty byte sequence as its argument.

Values are written and read with an own stack, so even long lists do not use the host stack. A function declared without `Io` gets a fresh instance on every call if the module has no imports. Functions declared with `Io`, and functions of modules with imports, keep using one instance per file for the whole run (0.26 C-2; separate from the instances created for functions without `Io`). If the module exports `dealloc : (i32, i32) -> ()`, it is called with the locations of the argument and the result after the result is read (D-3). If the module exports `_initialize`, it is called once when an instance is created (for modules without imports, on every re-creation; N37). Traps and results that do not fit the type are runtime failures. WASI `proc_exit` exits with the exit code as `Io.exit` does.

## Items the specification leaves to Rana

- Display of values without `inspect` (in a failed test): functions are `<function>`, values of types the full name of the constructor.
- Memory limit: default is half of physical memory (4GB if unknown), and at most half of the heap the JVM may use (a quarter of the memory by default, so an eighth of it), so that the limit is reached while half of the heap is still free, before the collector takes all the time. Over the limit, machines share one collection (a result near the limit counts as over; a heap filling past the limit is collected at once). `rana serve` collects again once it drops an instance that failed, so the requests after it are not measured with the memory it held. Changed with `--max-memory` or `RANA_MAX_MEMORY` (N118: `none` lifts the limit; an invalid `RANA_MAX_MEMORY` is the error E0802 where it is read; N123, N124).
- Control characters in diagnostics and test reports (S5): every character below U+0020 except line feed and tab, U+007F and U+0080-U+009F are written as in `inspect` (`\n`, `\u{1B}`). `inspect` itself writes the same range in strings as `\u{...}`, except `\n`, `\t` and `\r` (N119), and also other invisible characters (such as U+00A0 and U+200B) as in the 0.1 reference; the result read back as source gives the same value. In a quoted source line a tab is kept so that the caret lines up; in message texts it is written `\t`. Bytes that are not UTF-8 are shown as U+FFFD.
- Printed types (`rana check`, diagnostics) are cut off after 400 nodes, and the rest is written `...`. Types are kept as shared graphs while checking, so a type that doubles at each step (`f1: \x. f0 (f0 x)`, ...) costs the size of the graph, not of the printed tree.
- Notes (related positions) have no codes of their own (N116); their texts are kept in [docs/messages.tsv](messages.tsv) under the parent code (`E0616.note`), and `tools/gen_messages.py` checks them. The hint of S4 (wrap the right side in parentheses) is such a note, at the binding, added to the original error (E0296, E0451, E0407, E0262, E0408 or E0409), which keeps its code (N121); E0509, its code in 0.7, is retired.
- wasm extensions run on Chicory, which translates a module into JVM bytecode when it is loaded (the standard extension is translated when Rana is built); a module's memory is an array on the JVM heap, of the size the module uses. In the browser they run on the host's WebAssembly.
- The language server answers a message it cannot read (a bad `Content-Length`, JSON it cannot parse, nesting too deep) with the error -32700 and goes on; an exception while handling a request is the error -32603.
- WASI imports: WASI 0.1 (preview1), Chicory's implementation, changed so that paths are resolved as wasmtime resolves them. Standard input and output are those of Rana: an extension reads the same standard input as the program, so what one of them reads the other does not see. The current directory is opened as `.`. Arguments and environment variables are the same as those visible through `Io.args` and `Io.env`.
- How the state of a module declared without `Io` is reset: a fresh instance on every call. Results are not cached.
- How `Io.run` finds programs: searches `PATH` (as `execvp` does; the JVM's process start). The exit code of a program ended by a signal is 128 + the signal number.
- `IoError` description: the path and the OS error description.
- `Io.glob`: `*` also matches a leading `.`. `**` does not descend into symbolic-link folders.
- Origin of `Io.monotonic`: the origin of the JVM's `System.nanoTime` (fixed while Rana runs; `performance.now` in the browser). Seed of `Random.with-io`: 32 bytes of `java.security.SecureRandom` (`crypto.getRandomValues` in the browser).
- Depth limit of implementation search: 64.
- Warnings are written to standard error. There is no way to suppress them yet.
- `rana test`: results are `ok   full-name` / `FAIL full-name: reason`, followed by `;; tests: N, passed: M`. The failure reason of `Test.eq` is `description: actual X, expected Y`.

## Questions to the specification

Things the specification does not say, or that can be read two ways, are reported to the specification side as "questions to the specification" with a reproducing program (N84–N140 through 0.11.1, and N141+ from 0.12 onward, such as N147 for `Http`, N153 for names, N159 for the REPL, and N163–N165 for `Url`). Those with a decision are added as tests to `tests/cases/` (up to 0.11.1) or `tests/scala-cases/` (from 0.12 onward). The command-line tests (exit codes, the entry requirement, `Io.args`, the project folder, files starting with `_`, running a file with a `#!` line) are in `tests/cli_test.ml`.

Writing tests (`tests/cases/` and `tests/scala-cases/`):
- A single file, or a folder (loaded as a program; the expected result is written in `main.rana`).
- Directive lines start with `;; `.
- `;; expect: value` (the printed value) or `;; error: code` (an error with that code, such as `E0447`) on the first line. If it is not of the form of a code, the error text is checked for containing the string.
- `;; warning: code` (that warning is reported), `;; no-warning` (no warnings).
- `;; stdin-noeol` (no line break at the end of standard input).
- `;; mode: test` and a sequence of `;; out: line` (the output of the test command). `;; mode: check` likewise compares the output of the check command (`Name: Type` lines).
- A sequence of `;; out: line` is also used for standard output when the entry is `Io`. A sequence of `;; stdin: line` becomes standard input, and when it ends with `Io.exit` a final line `[exit N]` is added.
- A case test can also require notes of the error with `;; note: text` lines.
- Naming conventions: tests of the 0.2 specification examples are named `s2_*` (rewritten in 0.5 syntax), 0.4 are `f04_*` (`f04_eff_*` for effects), 0.5 are `f05_*` (`f05_spec_*` for examples), 0.6 are `v30_*` and `v31_*`, 0.7 are `v32_*`, 0.8 are `v33_*`, 0.9 are `v34_*` (`v34_a61_*` for `(has ...)`), 0.9.1 are `v35_*`, 0.10 are `v36_*` (`v36_a58_*`, `v36_a59_*`, `v36_a62_*`), 0.11 are `v37_*` (`v37_a71_*`, `v37_a68_*`), 0.11.1 are `v38_*`, and tests added in the Scala implementation live in `tests/scala-cases/`. The reproducers of the adversarial testing fixed in 0.7 (crashes, memory and time that grew too fast) are in `tests/adversarial_test.ml`; the speed items check that the time for an input 4 times larger stays well under 16 times.

## Out of scope or not supported

- What the specification puts out of scope (types as values, IANA time zone databases and non-Gregorian calendars, etc.).
- A persistent vector for `Array` (currently updates copy the array in O(n)).

## Built-in functions (private API)

The built-in functions, under the names of Ranuncula 0.16 (for the full public standard library listing, see [docs/stdlib-list.md](stdlib-list.md)). The target of the operation (a string or an array) is the last argument. Names starting with `#` are internal: the prelude uses them, and a program cannot write them (the operators `+ - * / ^ = < > <= >=` and `~` are the public names of `#Num.add` and the like).

- `Num.quot to-float to-fixed checked-div checked-mod integer? numerator denominator`
- `Float.to-num total-compare to-fixed`, and `Float.inf`, `Float.nan` in the prelude
- `Math.pow` (`Math.abs floor ceil round round-away sqrt exp log sin cos tan` are prelude names with implementations for `Num` and `Float`; `Math.pi` and `Math.e` are values)
- `Random.seed-of`; `Random.int`, `Random.float`, `Random.with-seed` and `Random.with-io` are the effect `Random` of the prelude, over the internal `#Random.int` and `#Random.float`
- `Io.print println eprint eprintln read-line read-all read-all-bytes read-file write-file read-bytes write-bytes remove-file make-dir args exit run now monotonic utc-offset env list-dir exists? file? dir? real-path current-dir glob` (`Io.read-lines` is in the prelude). The functions that can fail (`read-file write-file read-bytes write-bytes remove-file make-dir run list-dir real-path glob`) have types like `Text -> Eff {Io (Fail Error)} Text`. `Io.now` and `Io.monotonic` give milliseconds (`Io.monotonic` with the fraction of a millisecond); `Io.utc-offset` gives minutes
- `Eff.run`, `Test.run-io`; `Fail.fail` and the other names of `Fail` are in the prelude
- `Path.join join-all split parent name stem extension with-name with-stem with-extension absolute? normalize relative-to under?` (computed on strings only, without looking at the file system)
- `Text.get slice code-points from-code-points to-num join split lines words graphemes trim trim-start trim-end upper lower starts-with? ends-with? contains? index-of replace repeat pad-start pad-end` (the length of a `Text` is the common `length`; `empty?`, `reverse` and `cat` are common names)
- `Bytes.get slice of to-nums of-text to-text to-hex of-hex` (`length`, `empty?` and `cat` are common names)
- `Debug.trace`
- `Array.empty push get set of` (the other `Array.*` are in the prelude)
- `List.range sort-by` (the other `List.*` are in the prelude)
- `Map.empty singleton to-pairs keys of map-with-key filter-with-key`, `Set.empty singleton` (`length`, `filter` and `to-list` of a `Map` and a `Set` are common names)
- `Regex.compile matches? find find-all groups named-groups replace split`
- `Json.parse write write-pretty of-float` are prelude names over the internal `#Json.*` (`Json.get`, `Json.get-in`, `to-json` and `of-json` are in the prelude)
- `Url.parse write segments encode decode` and `Time.of-ms to-ms weekday parse-iso write-iso` are prelude names over the internal `#Url.*` and `#Time.*` (`Url.query-get` is written in the prelude)
