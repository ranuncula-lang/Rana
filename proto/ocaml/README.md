# Rana in OCaml (prototype)

An experiment: can one OCaml code base give both a native binary and a WASM one? It is not part of a release, and no
decision to move has been made. The main implementation is the Scala one; this is a port of its core (0.16.3).

It has the parser, the type checker, the optimizer, the lazy evaluator and the built-ins that the tests need.
`Regex` runs in plain OCaml (`src/rx.ml`). `extern` runs on wasmi in `dist/rana` (`build-native.sh`), on
the WebAssembly of Node.js in the Node.js version, and on the reference interpreter of WebAssembly, which is slow, in the
WASI version. Only the native version gives a module the files, clocks and `poll_oneoff` of WASI (below). What is said of a trap (R0008, E0703) is the same on all of them (`Wasm_host.traps`). `bin/main.ml`, which needs nothing but OCaml, has no engine (E0705).
`serve` and `bundle` need sockets, processes or the files beside `dist/rana`, so the WASM versions do not have them.

`Http.send` of `dist/rana` is `host/http_client.ml` (HTTP/1.1, a connection for each request) with rustls
(AWS-LC) for https; the certificates are those of the system, or of `SSL_CERT_FILE`. On Node.js it is `fetch`, in a worker
thread for which the main thread waits (`experiments/extern/js/http_fetch.ml`). It differs in what `fetch` decides: it
refuses some ports ("bad port"), joins headers of the same name, and words its failures in its own way. The WASI version
has no network: every request is a `NetworkError`.

Requests go through the proxy that the environment names, which the Scala version does not do: `HTTPS_PROXY` for https,
`HTTP_PROXY` for http, `NO_PROXY` for the hosts to reach without it (lower case too, and it comes first).

- `dist/rana` opens a tunnel with `CONNECT`, for http too, so a proxy that allows `CONNECT` to port 443 only refuses http.
  The proxy is `http://[USER:PASSWORD@]HOST:PORT`; https and SOCKS to the proxy are errors. `NO_PROXY` takes `*`, host
  names (their subdomains too), addresses, networks (`10.0.0.0/8`) and `:PORT` after them. `HTTP_PROXY` in capitals is
  ignored in a CGI program (where `REQUEST_METHOD` is set), as a request could set it there.
- On Node.js `fetch` does it (`NODE_USE_ENV_PROXY`, which needs Node.js 24), by its own rules: no networks in `NO_PROXY`,
  and a failure is `fetch`'s.

`rana serve` (`host/serve.ml`) takes the options of the Scala version and gives the same answers. One process does the
network; each request is evaluated in a child process, forked after the program was compiled.

- `--max-children N` (1 to 256), which the Scala version does not have, is how many requests are evaluated at once, each in
  a child. Without it there are 8 for each processor, at least 32. Other requests wait, up to `--timeout`.
  A child that answered is used again with the top-level values it has computed; one that failed or took too long ends.
- **`--max-memory` is the limit of each child process, not of the server.** All children together may take the number of
  children times as much: with the 32 children and the 1 GB of the defaults, up to 32 GB. There is no limit for all of
  them. On a small machine give a lower `--max-memory` or `--max-children`, or limit the whole service from outside (a container, systemd's
  `MemoryMax`). For example, with 2 GB of memory: `rana serve --max-memory 256M --max-children 4`.
- A request that is not proper HTTP/1.1 gets 400 (a line that ends with LF alone, no `Host`, two lengths), or 431 when its
  headers are over 256 kB. At most 600 connections are open at once. A client that takes nothing of its response for 30
  seconds loses the connection.

`rana bundle --target workers` (`host/bundle_files.ml`) writes the folder of a Cloudflare Worker, with the options of the
Scala version. `program.bin` is the checked and optimized program with what it uses of the prelude (`src/bundle.ml`), so
the Worker has neither the checker nor the prelude: `workers/main.ml` reads it, `workers/host.mjs` is the part in JavaScript.

- Nothing may block in a Worker. `Http.send` leaves the evaluator with its continuation (`Machine.Waiting`), and
  `Machine.resume` goes on when `fetch` has the response; other requests are evaluated in between.
- The files that are the same in every Worker come from `dist/lib/workers` (`build-wasm.sh`; `../lib/workers` from the
  folder of `rana` comes first). They must be built from the same sources as `rana`; if not, that is E0812.
- After a stack overflow of the engine, the next request starts with the program read again.
- `dune build` alone cannot make them, and `dist/rana` has `bundle` only once `build-wasm.sh` has run.

- `src/`: the implementation, without dependencies. `prelude.rana` is a copy of the one of the Scala version.
- `snapshot/`: the build checks the prelude once and puts the result in the program, in the format of `Marshal`, so no
  start and no `check` of the browser version does it again.
- `bin/main.ml`: the native program without `extern` and https. `native/`: the one with them, `dist/rana`; `rust/` is the
  static library that it links, with wasmi and rustls. `native/mem.c` is a `memcpy` for musl on x86-64, whose own made
  programs with many short texts take twice the time. `experiments/extern/js`: the one for Node.js. `wasi/main.ml`: the one for WASI.
  `workers/`: the one in a Cloudflare Worker. `browser/`: the browser version. `js/`: what those on JavaScript share.
- `test/compare.py`: runs all of `tests/` with the Scala version and this one, and compares exit code and output;
  `test/lsp_compare.py` compares the answers of `rana lsp`.
- `test/http.py`: `Http.send` against servers it starts: forms of responses, the time limit, good and bad certificates, proxies.
- `test/serve.py`: `rana serve`: the forms of HTTP/1.1, and its processes.
- `test/wasi.py`: WASI for `extern`: no path leads out of the folder, and what each call gives.
- `test/browser_compare.mjs`: the browser version gives the same as another one; `test/browser.mjs`: it gives the same in
  Chrome and Firefox, on the main thread and in a Worker, as on Node.js. Safari has not been tried.
- `test/traps.py`: each kind of trap has the same text on every host (`test/traps`).
- `test/workers.py`: a Worker in `wrangler dev` gives the answers of `rana serve`. Nothing is deployed.
- `THIRD-PARTY-NOTICES.txt`: the licenses of what `dist/rana` contains.
- `test/suites.py`: what CI runs (`.github/workflows/ocaml.yml`, beside the CI of the Scala version; no release depends on
  it): the test scripts of the Scala version and the cases, on the native version (x86-64 and Arm), Node.js 24, wasmtime 52, `wrangler dev`,
  Chrome and Firefox. What is
  not done yet, or differs by decision, is in `test/known-failures.txt`, with the reason; only other failures make it fail.

## WASI for extensions

`host/wasi.ml` has the calls of WASI 0.1 for the native version and the WASI version. What it takes from the system is in
`native/wasi_system.ml` and `native/wasi_stubs.c`, or from the WASI host in `wasi/wasi_system.ml` and `wasi/host.wat`.
`wasmi_wasi` is not used. A module sees the current folder as `.` and nothing outside it.

- A path is walked one name at a time, from an open folder to the next, and no system call follows a link. What a link holds
  is walked in the same way, so it may stay inside; an absolute one, or a `..` above the folder, is `EPERM`. A folder that
  another process replaces by a link in the meantime does not lead outside either.
- The root of a path is the folder of its descriptor, so `..` does not leave a folder that the module opened either. This, and
  the numbers of a few errors, differ from the Scala version; for the rest it gives the same.
- In the WASI version, an extension sees the current folder only, also when the host lets Rana use others
  (`wasmtime run --dir=/ --dir=.`). The interpreter of WebAssembly there is slow: a call with its arguments takes some 30 ms.
- This relies on the host: it must not follow a link when it is told not to. wasmtime 52 does not. `node:wasi` of Node.js 24
  does, so `dist/rana-wasi.js` gives extensions no files; running `code.wasm` in `node:wasi` in another way needs the variable
  `RANA_WASI_NO_FILES`. Other hosts have not been tried.
- Sockets and `proc_raise` are `ENOSYS`, where the Scala version traps. On Node.js (`dist/rana-node.js` and `dist/rana-wasi.js`), so are files, clocks and `poll_oneoff`.

## The browser version

`build-wasm.sh` makes `dist/browser`: `rana.js`, `rana_web.js` and `code-<hash>.wasm`, with the names and the interface of a
release of the Scala version, so the playground can take either. `browser/main.ml` has the functions, `browser/loader.mjs`
makes an ES module of the output of wasm_of_ocaml, and `browser/rana.js` is the interface.

- The results are those of the Scala version, field by field, for every source in `tests/` and `examples/`
  (`test/browser_compare.mjs`), except for what `test/known-failures.txt` lists.
- `maxMemoryBytes` counts what the values of the program take (`src/live.ml`), as the host does not tell the size of the heap.
- An overflow of the engine's stack cannot be caught in WASM; `rana.js` makes E0601 or R0016 of it, and the next call
  starts afresh.

## Build

Needs OCaml 5.4 and dune 3.17; for WASM also wasm_of_ocaml-compiler and js_of_ocaml 6.5, Binaryen, Menhir and Node.js 24.
`build-wasm.sh` downloads the reference interpreter from GitHub (`experiments/fetch.sh spec`).

```bash
dune build
```

With `extern` and https (needs Cargo). On Linux `dist/rana` is linked statically, with musl as its C library, and runs on
any distribution; this needs rustup, and `native/musl.sh` downloads and compiles musl and the runtime of OCaml for it:

```bash
./build-native.sh
```

```bash
./build-wasm.sh
```

`dist/rana-wasi.assets/code.wasm` runs by itself in wasmtime 52 (`wasmtime run --dir=. dist/rana-wasi.assets/code.wasm run
FILE`). `dist/rana-wasi.js` runs the same module through `node:wasi` and needs Node.js 24 (22 traps at the first OCaml
exception). `dist/rana-node.js` uses the JavaScript runtime of wasm_of_ocaml and works with Node.js 22 too.

## Design

The evaluator keeps its continuation on the heap, so the depth of ordinary recursion depends on memory only. Built-ins
that evaluate their arguments run the machine inside themselves and so use the stack of the host. At most
`Eval.max_nested` such runs are inside each other; beyond that, a built-in is left, what it needs is evaluated on the
heap, and it is called again from its start. That takes quadratic time for a long list with many unevaluated elements,
which a built-in that keeps its state in a `Value.rest` avoids (`Text.join`, `filter`, `fold` and those that read a
list first). The parser and the checker still use the host's stack;
on WASM an overflow of it stops the program, and OCaml cannot catch it there.

The evaluator itself calls no function values: the continuation, the rest of a built-in and the built-ins (`Value.op`)
are data, taken apart by a `match`. A call through a closure goes through the host in wasmtime 52. Closures are left in
the way back into the machine from a built-in (`Eval`), in built-ins that are rarely called, and in the checker. A new built-in gets a tag in `Value.op`, a line in
`Prim_sigs.list` and an arm in `Prims`.

`Compile` decides once, before the program runs, where no thunk is needed:
- An argument that a built-in evaluates anyway is evaluated in place (`Num2`, `Call_prim`, `Seq`).
- An addition, subtraction, multiplication or comparison whose operands have a value already, since the code before it
  evaluated them, is worked out at once (`Num2_now`). It ends and cannot fail. If an operand turns out not to be a small
  integer, it stays lazy. Divisions, calls and anything that could run long or fail always stay lazy.

`test/lazy` checks that this changes no meaning (`rana cases test/lazy`): the tests of the Scala version do not notice
if every operation on numbers in an argument is evaluated early.

The memory limit (`--max-memory`, `RANA_MAX_MEMORY`) is 1 GB by default on every host; an endless recursion ends there with R0001.
The WASM runtime does not report the size of the heap. For the limit the WASI version counts what the evaluator can
reach (`src/live.ml`), more often when the limit is near. It could not be much higher there: the heap of wasmtime ends at 4 GiB and its collector copies.

## Experiments

They are built only with `RANA_VENDOR=yes RANA_ROOT=$PWD`, after `experiments/fetch.sh` (but for `closures`).

- `experiments/extern/`: the program with a wasm engine: `spec` (the reference interpreter, in OCaml), `wasm3`,
  `wasmtime` (its C API, linked statically), and `js` (the WASM version on Node.js, which uses JavaScript's `WebAssembly`).
- `experiments/regex/`: `fuzz.py` compares `src/rx.ml`, or ocaml-re, with Rust's regex (`oracle/`) on random patterns.
  `experiments/regex-tables.py` makes `src/rx_tables.ml`.
- `experiments/closures/`: `bench.py` times small programs with several builds; `count.sh` counts the closures made and
  called, by function.
- `experiments/workers/`: a Cloudflare Worker that answers each request with the output of `app.rana` (`build.sh`, then
  `npx wrangler@4 dev` in `dist/workers`). `host.mjs` says how the loader of wasm_of_ocaml is made to take the module
  that the host compiled. Tried with `wrangler dev` only.
- `experiments/workers-http/`: the trial before `rana bundle`, which took the second way: a Worker whose handler calls `Http.send`, with two ways to wait for `fetch` where nothing may
  block: JSPI (the engine suspends the stack of wasm), and `Machine.Waiting` (the evaluator gives its continuation, and
  `Machine.resume` goes on with it). `build.sh`, then `test.sh`, which runs both in `wrangler dev`.
- `experiments/tls/`: an HTTPS request with ocaml-tls 2.1.5, linked statically (`build.sh`). It needs GMP (through Zarith).
  `no-gmp/build.sh` builds the same client without GMP: `no-gmp/z.ml` gives mirage-crypto-pk, which is not changed, what it
  uses of Zarith, with `src/big.ml`. Its `powm` is not constant-time, so it is for a client only: one that verifies
  signatures and takes ECDHE, never a private RSA key. `test.sh` runs clients against local servers, good and bad.
- `experiments/rustls/`: the same client with rustls, through the C API of rustls-ffi 0.15.8 (`build.sh`; AWS-LC, or ring
  with `CRYPTO=ring`). The feature `wasmi` puts wasmi in the same static library, as two with Rust's own library clash.
