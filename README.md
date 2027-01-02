# Ranuncula

Ranuncula is a statically typed functional programming language with algebraic effects, lazy evaluation, and exact rational numbers. **Rana** is its implementation and toolchain (this repository, [ranuncula-lang/Rana](https://github.com/ranuncula-lang/Rana)), and is also used as a short name for the language. The command is `rana` and source files use the extension `.rana`.

Current version: **0.16.3** (Ranuncula 0.16 Beta). See [CHANGELOG.md](CHANGELOG.md) for the release history from 0.1 through 0.16.3.

```
project { entry: Main.main, },

fact: Num -> Num,
fact: \n. case n
  | 0 -> 1
  | n -> * n (fact (- n 1)),

read-number: do {
  line <- Io.read-line,
  s <- Fail.from-maybe (IoError "no input") line,
  n <- Text.to-num s,
  pure n,
},

main: do {
  n <- Fail.catch (\e. 0) read-number,
  Io.println "fact \(n) = \(fact n)",
},
```

`read-number` is inferred as `Eff {Io (Fail Error)} Num`: it reads input (`Io`) and can fail (`Fail Error`); `<-` on the `Result` of `Text.to-num` raises `Fail` on `Err`. `Fail.catch` handles the failure, so `main` has only `Io` left.

## Contents

- [Documentation](#documentation)
- [Versions](#versions)
- [Usage](#usage)
  - [Names](#names)
  - [Sources to load](#sources-to-load)
  - [The entry](#the-entry)
  - [Commands](#commands)
- [Network and servers](#network-and-servers)
- [JSON](#json)
- [URLs and dates and times](#urls-and-dates-and-times)
- [Tools](#tools)
  - [rana fmt](#rana-fmt)
  - [rana lsp](#rana-lsp)
  - [rana repl](#rana-repl)
  - [rana doc](#rana-doc)
  - [Editors](#editors)
- [Browser version](#browser-version)
- [Building and development](#building-and-development)
- [License](#license)

## Documentation

- [docs/tutorial.md](docs/tutorial.md): start here to learn the language — small complete programs from the first `main` to effects, tests, and error messages.
- [docs/reference.typ](docs/reference.typ): the Ranuncula language reference (currently the 0.12 text until a later edition replaces it; additions from 0.13–0.16 — network and servers, JSON, entry effects `Fail`/`Random`, `.rana` sources, URLs, and dates/times — are described in this README). Earlier specifications are kept as records in [docs/draft/](docs/draft/).
- [docs/stdlib-list.md](docs/stdlib-list.md): the full standard library listing (types, functions, and implementations).
- [docs/errors.md](docs/errors.md): the full list of diagnostic codes (`E`, `W`, `R`).
- [CHANGELOG.md](CHANGELOG.md): detailed release history across versions.
- [docs/implementation.md](docs/implementation.md): a guided tour of the compiler and runtime internals.
- [docs/development.md](docs/development.md): building from source, repository layout, distribution, test suites, wasm extensions, implementation-defined details, and internal built-ins.

> **Note on older syntax:** 0.5 through 0.16 do not read the 0.4 syntax (items separated by layout, `ns`, `show`, interpolation with `{ }`), and there is no conversion tool. `rana fmt` does not add a missing `,`; the language server offers a quickfix that inserts it.

## Versions

Ranuncula and Rana share one version, `0.n.x` until 1.0. `n` goes up with a release that changes the language, and `x` goes back to 0. `x` goes up with a release that fixes only Rana and leaves the language unchanged. `rana --version` prints both, as in `rana 0.16.3 (Ranuncula 0.16 Beta)`; a release candidate keeps its `-rc.N` (`rana 0.12.0-rc.1 (Ranuncula 0.12 Beta)`). The `spec` item of `project { }` (`spec: 0.16`) is compared with the first two numbers of the running Rana's version, and a different value gives the warning W0010. Releases are tagged `v0.1.0`, `v0.2.0`, `v0.4.0`, ..., `v0.16.3` (there is no 0.3); a `v*` tag runs the release workflow, and a tag with a pre-release part (`v0.12.0-rc.1`) makes a GitHub pre-release.

Before 0.1 (Beta), the language specification and Rana had separate documents and versions; that period is called Draft. The Draft-period specifications are kept in [docs/draft/](docs/draft/), and the Draft-period Rana tags are renamed with the prefix `draft/`. In this documentation, `Dnn`, `Nnn` and `A-n` are the numbers of design decisions and questions counted through all periods; `Ann` (such as A14-5) refers to the decisions cited in the specifications.

Up to 0.11.1, Rana was written in OCaml; that implementation, with its README and implementation notes, is kept at the tag `v0.11.1` of [ranuncula-lang/Ranuncula](https://github.com/ranuncula-lang/Ranuncula) (archived), where the releases up to 0.11.1 live. From 0.12 Rana is written in Scala 3 and runs on the JVM, and in the browser as WebAssembly through Scala.js. It is developed and released in this repository (`ranuncula-lang/Rana`), against the tests of the OCaml rana 0.11.1, which it passes ([tests/UPSTREAM.md](tests/UPSTREAM.md)).

## Usage

A release ([ranuncula-lang/Rana releases](https://github.com/ranuncula-lang/Rana/releases), from 0.12.0) has, for each of Linux x86_64, Linux aarch64 and macOS aarch64, two bundles. Nothing else is needed for either; unpack one anywhere and put its `bin/rana` on the `PATH` (a symbolic link to it works).

- `rana-<version>-<os>-<arch>.tar.gz`, the native version, is the standard `rana` from 0.16.3: `bin/rana` is one executable made by GraalVM Native Image, and `lib/workers` holds the Worker runtime of `rana bundle --target workers`. It starts in a few milliseconds. On Linux it needs glibc 2.34 or later (Ubuntu 22.04, Debian 12, RHEL 9 and later) and zlib (`libz.so.1`).
- `rana-<version>-<os>-<arch>-jvm.tar.gz`, the JVM version: `bin/rana`, the jars, a Java runtime made by jlink and an AOT cache. It starts in about 0.2 s and computes long programs somewhat faster than the native version once the JIT has warmed up.

The two give the same results for the same programs (every case of the tests is compared; see [docs/development.md](docs/development.md#distribution)). One difference is the environment: the native version needs about 32 GB of address space to start, so under `ulimit -v` below that, use the JVM version.

```bash
tar -xzf rana-0.16.3-linux-x86_64.tar.gz
ln -s "$PWD/rana-0.16.3-linux-x86_64/bin/rana" ~/.local/bin/rana
```

macOS bundles are not signed: a bundle downloaded with a browser is quarantined, and `xattr -dr com.apple.quarantine rana-0.16.3-macos-aarch64` lifts it (one fetched with `curl` is not quarantined).

With Nix, `nix build github:ranuncula-lang/Rana` (or `nix build` in a checkout) builds the native version (`result/bin/rana`), `nix build .#rana-jvm` the JVM version, and `nix develop` gives JDK 25, sbt, Node.js 24, binaryen and Python (and `GRAALVM_HOME` for `tools/dist-native.sh`).

To build from source, see [docs/development.md](docs/development.md#building). Running the examples:

```bash
cd examples/sample && rana
rana test examples/tests.rana
rana -e '[1 ..= 3] |> map (\x. * x x) |> fold + 0'
```

### Names

A lower-case name may have `_` after its first character (`tag_name`, `published_at`, `_tag_name`; A74-d); `_` in front keeps its meanings (`_` alone, private names, holes such as `_a`). An upper-case name (a type, constructor, namespace or effect) with `_` after its first letter is E0128. The other characters are checked as the reference says (N153): a lower-case name has letters, digits, `-`, `?`, `_` and characters outside ASCII; an upper-case name ASCII letters and digits; a symbol name (`+`, `|>`, `<+>`) only the symbol characters `! $ % & * + - / < = > ? ^ | ~`; anything else (`a$b`, `?a`, `-x`, `b!c`, `Three-d`) is E0129. The names of the standard library are written with `-`.

### Sources to load

Rules for loading sources (A14-4, A14-5, N92):

- `rana` with a folder (or no argument, for the current folder) reads every `.rana` file directly in that folder. Subfolders and files whose names start with `_` are not read. File names and locations have no meaning in the program, and the same namespace written in two files is an error.
- Directly in a file, namespaces (`Name: { ... },`), `project { },` and bindings may appear. A namespace bound directly in a file is a top-level namespace (`Geo: { },` is `Geo`, not `Main.Geo`; N105). Value bindings outside a namespace are the contents of the namespace `Main`. Only one file of a program may have them; two such files are the error E0615, at the second file, with the first binding outside a namespace of the other file as its related position (N115). Such bindings together with an explicit `Main: { },` (in the same file or another) bind `Main` twice: the error E0616, at the explicit `Main`; the first binding outside a namespace is shown as its related position (a `note:` line, `relatedInformation` in the LSP server and `related` in the browser version; N113).
- Sources end with `.rana` (from 0.15; `.rncl` until 0.14). A folder's `.rncl` files are not read: the warning W0017 names them and suggests `git mv`. This holds for the folders of `libs` too. A `.rncl` file named on the command line is read, with the warning W0018.
- `rana FILE` reads only that file.
- `project { }` appears at most once in the whole program. Its items are `entry` (a full name such as `Main.main`), `spec` (a version written without quotes, `0.16` or `0.16.1`; the numbers are compared as numbers, so `0.10` is not `0.1`) and `libs` (A60).
- `libs: ["../geo-lib" "vendor/json"]` lists more folders to read. Paths start from the folder of the file with `project { }` (the folder of the program, or of the file given to `rana FILE`; `libs` is read in both cases). The `.rana` files directly in each folder are read (not subfolders, not files starting with `_`). A library file can only bind namespaces directly inside it: `project { }` or a binding of `Main` there is the error E0620, and a namespace alias such as `G: Geo,` (a binding of `Main`) is E0623, which suggests writing it inside a namespace of the library. The namespaces of a library are top-level namespaces; one also bound by the program is E0621, one bound by two libraries E0622. The `libs` of a library are not followed (a library has no `project { }`): the program lists every library it uses. A folder that does not exist is E0618, a folder written twice E0619 (folders are compared by their real paths, so `../json`, `./../json/` and a symbolic link to it are the same folder), and a value that is not a list of strings E0617 (or E0287). `rana check` prints the types of the library names too, `rana doc` documents the library files after the program's own files, and the LSP server checks the files of `libs` with the program (their errors are reported in their own files; hover and go to definition reach them).

### The entry

Entry-point rules (A14-5, A20-1, A43-13, N102, A78):

- `rana run` (and `rana` without a command) needs `entry` in `project { }`. Without it, the error E0457 is reported and nothing runs.
- If the entry has type `Eff {..} a`, it is executed and `a` is dropped. It may leave the effects `Io`, `Http`, `Fail e` and `Random` (A78); an effect of the program's own left there is a check-stage error that says to handle it with `handle` (E0540). `Fail e` needs `inspect` for `e` (E0575 otherwise): a failure that nothing handles writes `failed: ` and its inspect form on standard error (`failed: FileNotFound "n.txt"`) and the exit code is 1. `Random` is handled with a seed from the system, as `Random.with-io` does. (Rana wraps the entry in `Random.with-io` and a handler of `Fail` when they are left; the browser version's `run` gives exit code 1 and the line on the stream `err`.) If the entry is not `Eff` but has `inspect`, it is evaluated and printed in the `inspect` form. If its type is decided but has no `inspect` (a function, for example), it is the check-stage error E0545; if its type is not decided, E0460.
- `rana check`, `rana test`, `rana repl`, `rana doc` and `rana fmt` do not need an entry.

### Commands

- `rana [run] [FOLDER]`: loads the sources (above), evaluates the entry and prints it, or executes it if it is `Io`.
- `rana [run] FILE [ARG...]`: loads only the given file. The project folder (the base of `extern` paths) is the folder that contains the file.
- `rana [run|check|test] -e SOURCE [ARG...]`: the same as one input of the REPL for every subcommand (N92, N101): an expression is evaluated and printed in the `inspect` form (executed if it is `Eff {Io}`), and bindings are defined (`;; x y`). No entry is needed. With `rana test -e`, the `Test` bindings defined in the input are run and reported as by `rana test`, with the same exit codes (N106). Expressions in the input are not evaluated: each gives the warning W0016. An input without `Test` bindings reports `;; tests: 0, passed: 0` and exits with 0 (N111). The project folder is the current folder. To check or test a source as a file, pass the file.
- `rana [run] -- ARG...`: passes arguments to the program without giving a file.
- `rana [run] --max-memory SIZE ...`: memory limit (`512M`, `2G`, etc.). `SIZE` is a positive decimal integer, optionally followed by `K`, `M` or `G` (uppercase), and at least 1K, or `none` for no limit (N118); anything else (a value below 1K, `0`, a sign, a value that overflows, hexadecimal, lowercase units, spaces) is the error E0802 (S6). Can also be set with the environment variable `RANA_MAX_MEMORY`, in the same form; an invalid value there is also E0802 (it is not ignored). `RANA_MAX_MEMORY` is read only where the limit applies, the subcommands that evaluate: `run`, `test`, `repl`, `serve` and `-e` with every subcommand (N123). `rana check` of files does not evaluate and uses no limit, so it ignores `RANA_MAX_MEMORY`, as `fmt`, `lsp` and `doc` do. When `--max-memory` is given, `RANA_MAX_MEMORY` is not read at all (N124). The default is half of physical memory. The limit also applies to large single allocations: powers and built-in functions that create `Text` or `Bytes` (such as `Text.repeat`, `Text.replace`, `cat`, `Text.pad-start`, `Json.write`, `Regex.replace`, `Bytes.*`) check the result size against the limit and fail with R0001 when it is exceeded. A power too large for the number library (`^ 2 (^ 2 40)`) is also R0001.
- `rana check ...`: does not execute; prints the types of the definitions with their full names in the form `Name: Type` (`Main.fact: Num -> Num`), including implementations.
- `rana test ...`: evaluates the definitions of type `Test` in all namespaces and prints the results with full names.
- `rana serve [--host HOST] [--port PORT] [--timeout SECONDS] [--max-body SIZE] [--max-memory SIZE] [FILE | DIR]`: runs a server's entry as an HTTP/1.1 server (default `127.0.0.1:8080`, `--timeout 60`, `--max-body 10M`); see [Network and servers](#network-and-servers).
- `rana bundle --target workers [--out DIR] [--name NAME] [FILE | FOLDER]`: writes the files of a Cloudflare Worker that runs a server's entry (default `worker`).
- `rana fmt [--check] [FILE...]`: formats Ranuncula source files; see [rana fmt](#rana-fmt).
- `rana lsp [--delay SECONDS]`: starts the Language Server Protocol server; see [rana lsp](#rana-lsp).
- `rana repl`: starts the interactive REPL; see [rana repl](#rana-repl).
- `rana doc [--prelude] [--with-private] [FILE | FOLDER]`: generates Markdown documentation from `;;;` comments; see [rana doc](#rana-doc).

Options for `rana` itself go before the file (or `-e SOURCE`, `--`). Everything after the file, including words starting with `-`, is passed unchanged to the program, which receives them through `Io.args`.

```bash
rana run --max-memory 1G tool.rana input.txt --verbose
```

In this example `Io.args` is `["input.txt" "--verbose"]`. A `#!` line at the start of a source is skipped, so a file starting with `#!/usr/bin/env -S rana run` can be run directly once it is executable.

Errors and warnings go to standard error in the form `file:line:col: kind [code]: text` (example: ``main.rana:3:8: type error [E0447]: the name `nothing` is not defined``).

**Diagnostic codes**: every diagnostic and every runtime failure has a code. `E` is a check error (exit code 2), `W` a warning, `R` a runtime failure (exit code 3); the 4 digits are a serial number per category (`E01xx` and `E02xx` lexical and syntax, `E03xx` lowering, `E04xx`-`E05xx` types, names, implementations and patterns, `E06xx` loading, `E07xx` extension modules, `E08xx` command line, `E0999` and `R0999` internal errors; N107). When a range is full, new codes of that category take an unused hundred. A code never changes meaning once assigned; codes no longer used are kept as retired and are never given to another message. Codes whose meaning changed were given new numbers, and their old numbers are retired (for example, the syntax errors of 0.1, E0201-E0236, are now E0262-E0297; in 0.4 the self-reference errors E0421 and E0429 became E0530 and E0531, and E0612 became E0615). All text Rana prints is English. The list (code, text, category) is [docs/errors.md](docs/errors.md). The table of codes and texts is [docs/messages.tsv](docs/messages.tsv); `python3 tools/gen_messages.py` generates `docs/errors.md` and checks that the text after each code in the sources matches the table.

**Exit codes**

- `0`: finished normally.
- `1`: a `Fail` left at the entry was not handled (A78; `failed: ...` on standard error). The `n` of `Io.exit n` was outside 0-255. A test failed in `rana test`.
- `2`: not executed because of a check-stage error (syntax error, type error, non-exhaustive `case`, no entry, unreadable extension module, etc.). Command-line errors and unreadable source files also give 2.
- `3`: stopped by a runtime failure (out of memory, recursion too deep across built-ins `R0016`, a value that needs its own result, a trap inside an extension, a write failure on standard output or standard error — silent on a broken pipe — etc.). In `rana test`, a runtime failure during the evaluation of a test: that test fails, the other tests are still evaluated and reported (N99), and 3 takes precedence over test failures.
- `n`: `Io.exit n` (0-255).

## Network and servers

Added in 0.13 (A72, A70). The prelude has `Request`, `Response` and the effect `Http`, and `Error` has `NetworkError Text` and `HttpStatus Num`:

```
type Request: | Request (method Text) (url Text) (headers (List (Pair Text Text))) (body Bytes)
type Response: | Response (status Num) (headers (List (Pair Text Text))) (body Bytes)
effect Http { send: Request -> Result Error Response, }
Http.get: Text -> Eff {Http (Fail Error)} Response
Http.get-text: Text -> Eff {Http (Fail Error)} Text      ; a status other than 2xx fails with HttpStatus; UTF-8
Http.post: Text -> Bytes -> Eff {Http (Fail Error)} Response
Http.header: Text -> List (Pair Text Text) -> Maybe Text ; names compared without regard to case
```

`Http.send` is done by the host when no `handle` takes it, so `Http` may stay to the entry as `Io` does (`main: Eff {Io Http} Unit`), and a handler of `Http` can stand in for the network (in tests, for example). A request that gets no response is `Err (NetworkError ...)` (N147); `Http.get`, `Http.get-text` and `Http.post` raise it as `Fail Error`. Statuses 4xx and 5xx are responses. A handler of `Http` answers `Http.send` with `resume (Ok response)`, or `resume (Err error)` to stand in for a failure.

- The command (`java.net.http`): redirects (301, 302, 303, 307, 308) are followed up to 20 times (the 21st is `NetworkError "URL: more than 20 redirects"`); 303, and 301 and 302 after a POST, continue as GET without a body, as browsers do. When a redirect changes the origin (scheme, host or port), the `authorization`, `cookie` and `proxy-authorization` headers are dropped. Certificates are verified. The whole exchange, from connecting to the end of the body and over all redirects, has 30 seconds; then `NetworkError "timeout"`. A refused connection is `"URL: cannot connect"`, a host name that cannot be resolved `"URL: the host name cannot be resolved"`, a TLS failure `"URL: TLS: reason"`, a URL that is not http or https `"URL: not an http or https URL"`. The headers `Connection`, `Content-Length`, `Expect`, `Host` and `Upgrade` of a request are set by the client and left out when given. Response header names are in lower case.
- The browser version (`fetch`): redirects are the browser's. A failed fetch is `NetworkError "URL: the request failed (reason); the server may be unreachable, or may not allow requests from this page (CORS)"`. The contract's `run` cannot wait, so a program that sends a request runs with `runAsync` (below).

**A server's entry** (A72-6): an entry that is a function taking a `Request`, or giving a computation of `Response`, is the handler of a server (other functions are E0545 or E0459, as before). It must be `Request -> Eff R Response` where the effects `R` are among `Io`, `Http`, `Fail e` and `Random`, as for other entries (A78); a closed annotation with fewer (`Request -> Eff {Http} Response`) is accepted, and an entry without an annotation is used at that type. Another effect is E0572, another function type E0571. `rana run` (and `run` of the browser version) of a server's entry is E0573; `rana serve` of a program whose entry is not a server's is E0574. `Request.url` is the path and the query of the request (`/items?page=2`); the host is in the header `host`. Header names of a request are in lower case. The handler runs for each request; when it ends with a `Fail` that nothing handles (written with inspect, as `failed: "boom"`) or a runtime failure, or with a status outside 200-599 (R0011), or with an invalid response header name or value (R0014), or calls `Io.exit` (R0012), the answer is 500 `Internal Server Error` and the reason goes to standard error (the Worker's log) only, as `METHOD URL: failed: HttpStatus 404`. A `Random` left there gets a new seed for each request.

**`rana serve`** (the command only): an HTTP/1.1 server without TLS on `127.0.0.1:8080` (`--host`, `--port`). Options: `--timeout SECONDS` (default 60; a request that runs longer is cancelled and answered with 500 `R0015`), `--max-body SIZE` (default `10M`, or `none`; a larger request body is answered with 413), and `--max-memory SIZE` (or `RANA_MAX_MEMORY`; exceeding it answers with 500 `R0001`). Receiving a request (headers and body) is limited to 30 seconds. Requests are accepted on virtual threads and evaluated on a bounded pool of platform threads (so heavy requests do not block other requests), each with an instance of the program of its own (successful instances are reused so top-level values are computed once per instance; failed instances are discarded to release memory); the output of `Io.println` and the like goes out by whole lines, so lines of requests running at once are not mixed, and what is left without a line break goes out when the request ends (write failures on standard output or standard error do not stop the server). As in a Worker, standard input is empty and `Io.args` is `[]`; the files and processes of the machine can be used. A response to `HEAD`, or with the status 204, 205 or 304, has no body; `Content-Length`, `Transfer-Encoding` and `Date` are the server's.

**`rana bundle --target workers`**: checks the program (A70-2) and writes, into `--out` (default `worker`), a folder for `npx wrangler deploy`: `worker.mjs`, `program.bin` (the checked and simplified program with the prelude code it uses), `rana.wasm` (the body of Rana; a Worker cannot compile wasm from bytes, so it is a module that Cloudflare compiles, and the js-string builtins are given as JS functions), `rana_worker.js`, `host.mjs`, `regex.wasm`, the modules of `extern` in `ext/`, and `wrangler.toml` (only when it is not there yet; the Worker's name is `--name` or the folder's). A module that imports WASI is refused (E0814). The program is read once when the Worker starts; each request runs on a machine of its own. In a Worker (A70-3): `Http.send` is `fetch`; `Io.print` and `Io.println` go to `console.log`, `Io.eprint` and `Io.eprintln` to `console.error`, by lines; `Io.now` and `Random.with-io` work (`Io.now` and `Io.monotonic` advance only between I/O in a Worker); standard input is empty and `Io.args` is `[]`; files and processes fail with `IoError "PATH: not available in Workers"`. Top-level values are computed once per isolate and kept between requests; the memory limit of Rana cannot be checked there (the isolate's 128 MB limit applies).

```bash
# Run locally
rana serve --port 8080 server.rana

# Bundle and deploy to Cloudflare Workers
rana bundle --target workers --out worker server.rana
cd worker && npx wrangler deploy
```

## JSON

Added in 0.14 (A74):

```
Json.Json: | Json.Null | Json.Bool Bool | Json.Number Num | Json.String Text | Json.Array (List Json) | Json.Object (Map Text Json)
alias Json: Json.Json
Json.parse: Text -> Result Error Json
Json.write: Json -> Text                ; one line, no spaces
Json.write-pretty: Json -> Text         ; indented by two spaces
Json.of-float: Float -> Json
to-json: _a -> Json
of-json: Json -> Result Error _a
Json.get: Text -> Json -> Result Error a where a has of-json
Json.get-in: List Text -> Json -> Result Error a where a has of-json
```

The type is `Json` in the namespace `Json`; the prelude's alias `Json` names it outside (types and messages show `Json.Json`). Its constructors are written with the namespace (`Json.Null`, `Json.Object m`), and `inspect` shows them so. `Error` has `InvalidJson Text`.

- Reading: the grammar of RFC 8259; whitespace is space, tab, LF and CR (a byte order mark is an error). Numbers are exact (`1.5e-3` is `3/2000`) and expanded lazily when used; an exponent beyond 10000 (the same limit as number literals and `Text.to-num`) is `Err OutOfRange`. `\uXXXX` (ASCII hexadecimal digits only) and surrogate pairs become one character; an unpaired surrogate is `InvalidJson`. Of a key written twice, the last value counts. A failure says where, `InvalidJson "line 3, column 7: expected ':', found '1'"` (columns count characters). Nesting has no limit (the reader keeps its own stack).
- Writing: keys in the order of the `Map` (`compare` of `Text`). A number with a finite decimal expansion is written exactly: a whole number with all its digits, others as JavaScript writes numbers (plain from 1e-6 up to 1e21, else with an exponent, `1e-7`, except that an exponent beyond what `Json.parse` reads, ±10000, is written in the plain form, so that `^ 2 -40000` reads back); other numbers are rounded to 17 significant digits (`0.33333333333333333`). Strings escape only `"`, `\` and U+0000-U+001F (`\n`, `\r`, `\t`, `\b`, `\f`, else `\u00XX`). `write-pretty` puts each element and key on its own line, `"key": value`, and writes empty arrays and objects as `[]` and `{}`.
- `Json.of-float`: the shortest decimal that reads back as the same `Float` (NaN and the infinities are `Null`, -0.0 is 0).
- `to-json` and `of-json` have implementations for `Num`, `Float` (the nearest Float), `Text`, `Bool`, `List a`, `Maybe a` (`None` is null), `Map Text v` and `Json`; not for `Bytes`. `derive json` makes both: named fields are an object with the field names as keys, positional fields an array, a type whose constructors have no fields a string (`"Red"`), and with two or more constructors one with fields is `{"Circle": {"radius": 2}}` (or `{"Rect": [1, 2]}`), one without fields a string. Reading ignores keys the type does not have, and a missing key reads as null (so a `Maybe` field is `None`; another type fails with `missing`). A field whose type has no `to-json` and `of-json` is an error, as for the other `derive` names (E0466).
- Failures of `of-json`, `Json.get` and `Json.get-in` are `InvalidJson` with the path: keys joined by `.`, array positions as `[i]`, the constructor's name for `{"C": ...}` (`"author.login: expected a string"`, `"labels[1]: expected a string"`, `"[0].Circle.radius: expected a number"`, `"author.login: missing"`).

## URLs and dates and times

Added in 0.16 (A76, A77):

```
Url.Url: | Url.Url (scheme Text) (host Text) (port (Maybe Num)) (path Text) (query (List (Pair Text Text))) (fragment (Maybe Text))
alias Url: Url.Url
Url.parse: Text -> Result Error Url
Url.write: Url -> Text
Url.segments: Text -> List Text
Url.query-get: Text -> Url -> Maybe Text
Url.encode: Text -> Text
Url.decode: Text -> Result Error Text

Time.DateTime: | Time.DateTime (year Num) (month Num) (day Num) (hour Num) (minute Num) (second Num) (ms Num)
Time.of-ms: Num -> Num -> Time.DateTime            ; offset in minutes, UNIX milliseconds
Time.to-ms: Num -> Time.DateTime -> Result Error Num
Time.weekday: Time.DateTime -> Num                  ; 1 (Monday) to 7 (Sunday)
Time.parse-iso: Text -> Result Error Num
Time.write-iso: Num -> Num -> Text
Io.utc-offset: Io Num
```

`Error` has `InvalidUrl Text` and `InvalidTime Text`; the text says what is wrong (`InvalidUrl "the character U+0020 cannot be in the path"`, `InvalidTime "the day 30 is not in 2026-02, which has 28 days"`). The details Rana chose:

- `Url.parse` reads a URI reference of RFC 3986: a URL with a scheme, or a relative reference (`/items?page=2`, `items/42`, `//host/x`), whose scheme and host are `""`. The scheme and the host are lower-cased (in a host, the hex digits of `%XX` are upper-cased); nothing else is normalized (no punycode, no `.` and `..`). An IPv6 host keeps its brackets (`"[::1]"`): IPv6 addresses (with an IPv4 tail) and IPvFuture are checked, a zone (`%25eth0`) is not read. User information (`user@host`) is `InvalidUrl`, since `Url` has no field for it. An empty port (`http://a:/`) is `None`; a port is any digits (no upper limit). A character outside ASCII is read as its UTF-8 bytes in `%XX` (upper case) in the path, the query and the fragment (N163): the path of `https://example.com/日記` is `/%E6%97%A5%E8%A8%98`. In the host it is `InvalidUrl` (N165): Rana does not convert names (IDNA), and the message asks for punycode (`xn--r8jz45g.jp` for `例え.jp`). Otherwise each part may hold only the characters RFC 3986 allows there, and `%` must be followed by two hex digits; anything else (a space, `<`) is `InvalidUrl`.
- The path and the fragment are kept as written (encoded). The query is split at `&`; empty pieces are left out; a piece without `=` is the key with the value `""`; `+` is a space and `%XX` is decoded, and each part of the bytes that is not UTF-8 becomes U+FFFD (`?q=%FF` gives `"\u{FFFD}"`, N163; `Url.decode` still fails there). `/?` has the query `[]`.
- `Url.write` writes `scheme:`, `//host:port` when the host is not empty or there is a port, the path, `?` and the pairs encoded with `Url.encode` (a space is `%20`) joined by `&` (nothing when the query is `[]`), and `#fragment`. Characters that cannot be in the scheme, the host (keeping valid IP literals as written), the path or the fragment are percent-encoded (`%` is kept when it starts a valid `%XX` in the host, and kept in the path and fragment), so reading the result back never changes the host. A path that would be misread gets a prefix: `/` after a host, `//` (an empty host) before a path starting with `//`, `./` before a relative path whose first segment has `:`. So `file:///etc/hosts` is written `file:/etc/hosts`, and `/?` is written `/`: URLs of the same meaning.
- `Url.segments` decodes each part without `+` (a `+` in a path is a `+`); a part that cannot be decoded stays as written.
- `Url.decode` turns `%XX` into bytes and other characters into their UTF-8; `+` stays `+`; bytes that are not UTF-8 are `InvalidUrl`.
- Times are UNIX milliseconds (`Num`), offsets minutes east of UTC. A fraction of a millisecond or of a minute of the offset is cut toward negative infinity, in `Time.of-ms`, `Time.to-ms` and `Time.write-iso` alike. Years have no limit (days are counted with big integers).
- `Time.to-ms` checks that every field is a whole number in its range (month 1-12, day 1 to the days of the month, hour 0-23, minute and second 0-59, ms 0-999); the year may be any whole number. `Time.weekday` uses only the year, the month and the day, and carries a month or a day out of range (month 13 is January of the next year).
- `Time.parse-iso` reads `YYYY-MM-DD` and `YYYY-MM-DDThh:mm:ss`, then an optional `.` and 1 to 9 digits, then nothing (UTC), `Z` or `+hh:mm`/`-hh:mm` (hh 00-23, mm 00-59). The seconds are needed; `T` and `Z` are upper case; second 60 and hour 24 are `InvalidTime`.
- `Time.write-iso` writes an offset of 24 hours or more with as many hour digits as it needs (`+25:00`); `Time.parse-iso` does not read it, nor the extended years.
- `Io.utc-offset` is the offset of the default time zone now (the JVM's, or the browser's `Date`); on Workers it is `0`.

## Tools

### rana fmt

```bash
rana fmt main.rana lib.rana
rana fmt --check *.rana
```

- `rana fmt FILE...`: formats the files in place.
- `rana fmt`: formats standard input to standard output.
- `--check`: does not rewrite. Prints the names of files that need formatting and exits with 1 (0 if none, 2 on a syntax error).

Rules (`rana/shared/src/main/scala/rana/tools/Fmt.scala`):
- The tokens and the line breaks of the source are kept. No line breaks are added and long lines are not wrapped. At most one blank line is kept.
- A missing `,` is never added: a source without the `,` that ends an item is a syntax error (E0119) and is not formatted.
- One space between tokens. No space after an opening bracket, and none before a closing bracket, `,`, `:` or the `.` that ends the parameters of a lambda. One space after `,`, `:` and that `.` (`\x. body`). No space after `\` and `@`, and after `..` only when the source had one (`\x`, `inspect@Point`, `..rest`). The `{ }` of a block has one space inside (`{ a: 1, + a 1, }`); the `{ }` of an effect row has none (`Eff {Io (Fail Error)} a`).
- Indentation is only for the eye (A48) and is 2 per level. Inside a block (the file, a namespace, `{ }`, `do { }`, `project { }`, `effect { }`), a line that starts an item is indented 2 more than the line with the `{` (0 directly in the file), and a line that continues an item 2 more than that. Inside `( )` and an effect row, a line is indented 2 more than the line with the opening bracket. Inside `[ ]` and `%{ }`, when the first element is on the line of the opening bracket, the following lines align with it. A closing bracket at the start of a line aligns with the line that opened it.
- A comment line takes the indentation of the next code line. All comments are kept, as are strings (also multi-line ones, and their `\( )` interpolations), a leading BOM and a `#!` line.
- Column widths are counted per grapheme cluster; a cluster containing a character whose East_Asian_Width is W or F counts as 2.
- The syntax tree does not change. `rana.FmtTest` (the port of the OCaml rana's `tests/fmt_test.ml`) checks, for all test sources, examples, the prelude and the code examples of the reference ([docs/reference.typ](docs/reference.typ)), that the syntax tree does not change and that formatting twice gives the same result.
- Line endings become LF. Tabs become spaces.

From an editor (such as Helix's `formatter`), call it without a file name. A source with a syntax error is not formatted: nothing is written to standard output and the exit code is 2.

### rana lsp

```bash
rana lsp
```

An LSP (Language Server Protocol) server over standard input and output. JSON-RPC and JSON reading and writing are implemented in the repository (`rana/jvm/src/main/scala/rana/Lsp.scala`, `Json.scala`).

- Diagnostics (`textDocument/publishDiagnostics`): checks on open and on change and reports errors and warnings. `code` is the diagnostic code, `severity` is 1 for errors and 2 for warnings, `source` is `rana`.
- Hover: the type of the name and the `;;;` description just before its definition.
- Go to definition: names in namespaces (also in other files, and through aliases `A: B,`), bindings in `{ }` and `do { }`, variables in `case` patterns, lambda parameters. Names of the prelude give `null`.
- Completion: names visible at the position. After a trailing `.`, as in `List.`, the names in that namespace (also through aliases).
- Formatting (`textDocument/formatting`): the same result as `rana fmt`. `null` on a syntax error.
- Code actions (`textDocument/codeAction`): for a missing `,` (E0119), a quickfix that inserts `,` where the diagnostic points: right after the item, before the line break that the next item starts on.
- Positions: if the client lists `utf-8` in `capabilities.general.positionEncodings`, columns are UTF-8 bytes; otherwise they are UTF-16 code units. The chosen encoding is returned as `positionEncoding`.
- Libraries (A60): the folders of `libs` are checked with the program. Diagnostics in their files are published for those files, and hover and go to definition reach their names. A file of a library folder opened by itself is checked with its own folder (the server does not know which program uses it).
- Loading: when the folder of the opened file holds two or more `.rana` files directly (not counting names starting with `_`) and the file is one of them, the whole folder is checked as one program, as `rana check` would. Otherwise (a file whose name starts with `_`, or the only file in its folder) the file is checked alone as a single source.
- Unsaved changes (the editor buffer contents) are used for checking. A check runs 0.3 seconds after the last change (changeable with `--delay seconds`; before hover, go to definition and completion it checks without waiting).
- When a syntax error prevents reading, hover and completion are answered from the last successful check.
- If the environment variable `RANA_LSP_LOG` is set, the time taken by each check is written to standard error.

### rana repl

```bash
rlwrap rana repl
```

Evaluates the input as a single source and prints the result (use `rlwrap` or similar for line editing and history).

- Bindings (`name: value`, type annotations, `type`, `alias`, `effect`, namespaces `Name: { }`) are remembered as definitions and can be used in later inputs. Redefining a name drops the earlier input that contained the previous definition.
- Any other input is evaluated as an expression by binding it to an internal entry. If its type is `Io`, it is executed.
- The `,` that ends the input may be left out (`x: 1` and `x: 1,` are the same). Inside one input, the items still need `,` (`x: 1, y: 2`).
- Continuation lines (`....>`) are read only while a bracket, a string or an interpolation `\(` is open (S2). Brackets inside strings and inside an interpolation's strings are not counted. A line with only spaces does nothing, and the previous input is never run again. An input (and `-e SOURCE`) is parsed on its own: a `)` that closes no bracket is the syntax error E0809, an input that ends inside a bracket is E0808, and errors point into the input, never into the lines Rana adds around it.
- `:type expr` shows the type, `:defs` the remembered definitions, `:reset` drops the definitions, `:quit` (or end of input) exits.

```
rana> sq: \(n Num). * n n
;; sq
rana> sq 12
144
rana> sq 1/3
1/9
rana> :type sq
Num -> Num
```

### rana doc

```bash
rana doc geo.rana > geo.md
rana doc --prelude
```

Writes, as Markdown, the `;;;` comments on the lines directly before each definition, together with the definition's full name and type (control characters are escaped as in diagnostics, S5). With `--prelude`, the prelude is followed by the built-in functions (implemented inside Rana) with their declared types, by namespace. Without a file, reads the sources of the current folder. For a type, the constructors are also shown. Private names starting with `_` are shown only with `--with-private`. A program without an entry (a library) can be read. In a single source, the loose bindings are listed under `Main`.

> **Note on regular expression complexity:** `Regex.*` uses Rust's linear-time regex engine, so catastrophic backtracking (`^(a+)+$`) does not occur. However, repeated searches (`Regex.find-all`, `Regex.split`, `Regex.replace`) can still take O(n^2) time on patterns with unanchored alternation or lazy quantifiers (such as `a*?b|a`) when each match scans ahead to the end of the text. The same holds for a pattern that, at every match, looks ahead to the end of the text for an optional or failing part, such as `a(.*b)?` on a text of many `a` and no `b`: each of the n matches reads the rest of the text.

### Editors

The tree-sitter grammar and queries (highlighting, indentation, text objects, locals) are in [rei78-4e/tree-sitter-ranuncula](https://github.com/rei78-4e/tree-sitter-ranuncula) (version 0.11.0 for Ranuncula 0.11). Put `rana` on your `PATH`.

#### Helix

Add the following to `~/.config/helix/languages.toml`. How to fetch the grammar and where to put the queries is described in the `tree-sitter-ranuncula` README.

```toml
[language-server.rana]
command = "rana"
args = ["lsp"]

[[language]]
name = "ranuncula"
scope = "source.ranuncula"
file-types = ["rana"]
comment-token = ";"
indent = { tab-width = 2, unit = "  " }
grammar = "ranuncula"
language-servers = ["rana"]
formatter = { command = "rana", args = ["fmt"] }

[[grammar]]
name = "ranuncula"
source = { git = "https://github.com/rei78-4e/tree-sitter-ranuncula", rev = "main" }
```

#### Emacs (eglot)

`eglot` is built in since Emacs 29. Add the following to `init.el`.

```elisp
(define-derived-mode ranuncula-mode prog-mode "Ranuncula"
  (setq-local comment-start "; "))
(add-to-list 'auto-mode-alist '("\\.rana\\'" . ranuncula-mode))
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs '(ranuncula-mode "rana" "lsp")))
(add-hook 'ranuncula-mode-hook #'eglot-ensure)
```

Format with `M-x eglot-format-buffer`.

#### VS Code

`editors/vscode/` in this repository contains a minimal extension that only starts `rana lsp` (using [vscode-languageclient](https://code.visualstudio.com/api/language-extensions/language-server-extension-guide)).

```bash
cd editors/vscode
npm install
npx @vscode/vsce package
code --install-extension rana-ranuncula-0.16.3.vsix
```

If `rana` is not on your `PATH`, set `ranuncula.ranaPath` to the location of the executable. Format with "Format Document"; the quickfix for a missing `,` is in "Quick Fix". There is no highlighting (the extension has no TextMate grammar).

## Browser version

The WebAssembly version loaded by the playground. It is built with Scala.js and used through the default export of the ES module `rana.js` (`web/rana.js`).

```js
import rana from "./rana.js";
const r = rana.run(source, { stdin: "", args: [], maxMemoryBytes: 256 * 1024 * 1024 });
// r = { events: [{ stream: "out" | "err", text }], exitCode, value, diagnostics }
```

- `run(source, { stdin, args, maxMemoryBytes })`: `{ events, exitCode, value, diagnostics }`. `value` is the display of the entry when it is not `Io`, and `null` when it is `Io`. As with `rana run`, the source needs `project { entry: ..., },` (E0457 otherwise).
- `runAsync(source, { stdin, args, maxMemoryBytes })`: the same as `run`, as a Promise; the program may wait for the host (`Http.send` with `fetch`).
- `check(source)`: `{ diagnostics }`.
- `test(source)`: `{ results: [{ name, pass, message }], exitCode, diagnostics }`.
- `tokenize(source)`: `[{ from, to, kind }]`. `kind` is one of `comment`, `doc-comment`, `string`, `escape`, `interpolation` (the `\(` and `)` of a string interpolation), `number`, `keyword` (the 14 reserved words), `type` (names starting with an upper-case letter, also after `Name.`), `sugar` (`#record(`, `#copy(`, `#re(`, `%{`), `wildcard` (`_`), `private` (names starting with `_`), `identifier`, `symbol` (brackets, `:`, `,`, `\`, `@`, `->`, `<-`, `|`, `.`, `..`, `..=`). Negative number literals (`-3`) are `number`.
- `version`, `languageVersion`: `"0.16.3"`, `"Ranuncula 0.16 Beta"`.
- A diagnostic is `{ severity: "error" | "warning", message, from, to, code }`. `message` has the form `kind [code]: text`. Positions are UTF-16 code units from the start of the source. Diagnostics without a position (runtime errors) have `from` and `to` set to 0. An error with related positions (E0616, N113; the hint of S4, N121) also has `related: [{ from, to, message }]`. The browser version checks a single source, so E0615 (two files with bindings outside a namespace; N115) does not occur there. Message texts are escaped as in the command (S5).
- There is only one source (`main.rana`), read in the same way as a file, so `run` needs `project { entry: ..., },`.
- Encoding: an unpaired surrogate in the source is a syntax error at its position (E0607). In `args` and `stdin`, each unpaired surrogate becomes one U+FFFD. Only `tokenize` replaces them before splitting, so that it never stops.
- Input and output: `Io.print`, `Io.println`, `Io.eprint`, `Io.eprintln` and `Debug.trace` (stream `"err"`) are appended to `events`. `Io.read-line`, `Io.read-lines` and `Io.read-all` read `stdin`, `Io.read-all-bytes` reads `stdin` encoded as UTF-8, and `Io.args` reads `args`. `Io.exit` stops execution and returns `exitCode`. `Io.now` uses `Date.now`, `Io.monotonic` uses `performance.now`, `Random.with-io` takes its seed from `crypto.getRandomValues`. The file and process functions (`Io.read-file`, `Io.write-file`, `Io.run`, `Io.glob`, etc.) raise `Fail.fail (IoError ...)`; `Io.current-dir` gives `"/"`; `Io.exists?`, `Io.file?` and `Io.dir?` give `False`; `Io.env` gives `None`. `exitCode` is the same as the native exit code.
- Extensions: a module with imports (WASI etc.) is an error at load time. Files cannot be read, so the only module usable with `extern` is the standard regular-expression extension, which is built in.
- Memory limit (`maxMemoryBytes`, default 256MB): checked against JS heap usage (`process.memoryUsage().heapUsed` on Node.js, `performance.memory` on Chrome's main thread). The limit is the given value plus the usage when evaluation starts, and execution ends with an out-of-memory error when it is exceeded 8 times in a row (checked every 65536 evaluation steps). Where usage cannot be measured (a browser Worker), it is estimated from the depth of the evaluation stack (512 bytes per frame).
- When an expression nested too deeply overflows the wasm stack (`RangeError`), a diagnostic with code `E0601` is returned instead of an exception. The API can still be used afterwards.
- Extensions are loaded with the synchronous `WebAssembly.Module`, so it is meant to run inside a Worker.

Build and test (JDK 22 or later, sbt, Node.js 24.15 or later, and binaryen's `wasm-opt`, for example `npm install -g binaryen@132`):

```bash
sbt ranaJS/fullLinkJS
tools/dist-browser.sh dist/browser
tools/test-browser.sh
```

The outputs are `rana.js`, `rana_web.js` (the Scala.js output with its loader), `code-<hash>.wasm` (the body of Rana; `<hash>` is the first 20 hex digits of its SHA-256), with `LICENSE` and `THIRD-PARTY-NOTICES.txt`. `rana_web.js` names the body as `"./code-<hash>.wasm"`, which the playground reads. `dist-browser.sh` passes the body through `wasm-opt -O1` (about 7% smaller and faster to start; `WASM_OPT=none` skips it, see [docs/todo.md](docs/todo.md)). The standard regex extension is built into the body, so there is no `regex.wasm` as in the OCaml release (the command line bundle has it built in as well). When a release tag is pushed, CI (`.github/workflows/ci.yml`) attaches them to the GitHub release.

The browser version uses these WebAssembly features: garbage collection (WasmGC), tail calls, exception handling with exnref (`try_table`), and JS string builtins (`wasm:js-string` with imported string constants). There is no fallback for an engine that lacks one of them: the module does not load. The first versions that have all four, from the feature table of webassembly.org (`features.json` of WebAssembly/website):

- Chrome 137 (and browsers built on the same Chromium: WasmGC 119, tail calls 112, exnref 137, string builtins 130)
- Firefox 134 (WasmGC 120, tail calls 121, exnref 131, string builtins 134)
- Safari 26.2 (WasmGC 18.2, tail calls 18.2, exnref 18.4, string builtins 26.2)
- Node.js 24.15 (checked here: 24.0 stops with "Invalid opcode 0x1f (enable with --experimental-wasm-exnref)", 24.15 and 26 run it without flags; the table lists string builtins behind a flag for Node.js, which these versions do not need)

The tests run on Node.js 26 and on the Chromium of Playwright (`tools/test-async-chrome.mjs`); Firefox and Safari have not been tried.

It is built from the same sources as the JVM version; only the environment-dependent part (`rana.platform.Platform`) differs. Its numbers use JS BigInt.

## Building and development

For building from source, repository layout, distribution scripts, test suites, WebAssembly extension ABI, implementation-defined details, and internal built-ins, see [docs/development.md](docs/development.md).

For a guided tour of the compiler and runtime internals, see [docs/implementation.md](docs/implementation.md).

## License

Ranuncula and Rana are licensed under the Mozilla Public License 2.0 (MPL-2.0). See [LICENSE](LICENSE). The software that its bundles and its browser build contain (Scala, Chicory, ASM, the OpenJDK runtime, Scala.js, Rust's regex crates, the Unicode data) is listed with its licenses in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt); both files are in every bundle and next to the browser files.
