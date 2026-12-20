# A70 prototype: Ranuncula programs on Cloudflare Workers

This folder is a prototype on the branch `claude/a70-workers` (not for `main`). A program whose entry is
`Request -> Eff {Http Io} Response` (the part of A72 it needs) runs as the `fetch` handler of a Worker. The
program is checked once when the Worker is made (A70-2); the Worker reads the checked, simplified code.

## What was added for it

- Prelude: `type Request` (method, url, headers, body), `type Response` (status, headers, body) and
  `effect Http { send: Request -> Response, }`. `Request.url` is the path and the query.
- `rana.check.Checker.serverEntry`: the entry is used at `Request -> Eff {Http Io} Response` (this also selects
  `pure` of `Eff` for an entry without a type annotation). Errors E0570 and E0571.
- `rana.Server`: `bundle` checks a program, simplifies it, keeps the code reachable from the entry and writes it
  with `Snapshot.writeProgram` (the same object graph format as the prelude snapshot). `Server.Instance` reads it
  and runs the entry for each request on a machine of its own; `Http.send` is done by the host when the program
  does not handle it (`Machine.hostOps`), with `fetch` in the browser build.
- `Platform.httpSend` (fetch, or java.net.http on the JVM) and `Platform.wasmLoadStd` (a standard extension the
  host compiled).
- The browser build takes its wasm helpers from `globalThis.__ranaHost` when it is there, as a Worker cannot
  make code from strings (`js.eval`).
- `rana.ServerTool` (JVM): `bundle FILE.rncl OUT.bin` and `request OUT.bin METHOD URL`.
- `WebMain.workerLoad` and `WebMain.workerHandle`, the functions the Worker calls.

## Making and running a Worker

```bash
sbt ranaJS/fullLinkJS "export ranaJVM/Runtime/fullClasspath"
```

```bash
tools/dist-browser.sh target/browser-dist
```

```bash
java -cp "$(cat rana/jvm/target/classpath.txt)" rana.ServerTool bundle workers/examples/hello.rncl /tmp/hello.bin
```

```bash
node workers/build.mjs /tmp/hello.bin /tmp/w-hello
```

```bash
cd /tmp/w-hello && npx wrangler dev
```

`build.mjs` writes `rana.wasm` (the body, compiled by the host), `regex.wasm` (the standard extension),
`program.bin` (the checked program), `rana_worker.js` (the Scala.js output and its loader), `host.mjs`, `t0.mjs`,
`worker.mjs` and `wrangler.toml`. `/__rana` gives the version and measurements.

## Findings (wrangler 4.176.0, workerd 2026-12-16 with V8 16.0; Node.js 26 for the phases)

- A Worker cannot compile wasm from bytes: `new WebAssembly.Module(bytes)` gives "Wasm code generation disallowed
  by embedder". The body is given as a module of the Worker (`import m from "./rana.wasm"`, CompiledWasm) and
  instantiated with `WebAssembly.instantiate(module, imports)`.
- The host compiles that module without compile options, so js-string builtins are not on:
  `WebAssembly.Module.imports` still lists 8 `wasm:js-string` imports and 3281 string constants. They are given as
  JS functions (`jsStringPolyfill` in build.mjs: test, fromCharCode, fromCodePoint, charCodeAt, codePointAt,
  length, concat, substring, equals; none passes arrays) and a Proxy that gives each constant's name. In Node.js
  the cost is about 5% on fib 20 (8.2 against 7.7 ms) and 8% on building a text of 2000 numbers (1.36 against
  1.25 ms). WasmGC, tail calls and exnref (`WebAssembly.JSTag`) work in workerd.
- The standard regex extension is compiled from bytes at run time in the browser build; in a Worker it is given
  as a second module (`regex.wasm`). The helpers that call wasm modules are made with `js.eval` in the browser
  build ("Code generation from strings disallowed"); `host.mjs` gives them as code.
- Size (`wrangler deploy --dry-run`): 2747.76 KiB, 951.27 KiB with gzip, without the regex extension; 3672.21 KiB,
  1266.78 KiB with gzip, with it. The body (2,759,933 bytes) still holds the regex extension as base64 (about
  1.26 MB), which a Worker does not use. A checked program: hello 1,957 bytes; examples/effects.rncl 9,370 bytes;
  hello without leaving out unused prelude code 56,897 bytes.
- Startup: in workerd, starting the server and answering the first request took about 85 ms against 35 ms for an
  empty Worker (so about 50 ms for compiling the body, Scala.js's start, reading the program and the first
  request). Inside a Worker, `performance.now()` does not advance during startup. In Node.js: compiling the body
  20 ms, instantiating and starting 14 ms, reading the program 7 ms (prelude code 1.7, program 2.1, compiling the
  code 0.8).
- Time per request (in the Worker, mean of 200 or 1000, timer resolution 1 ms): `/` 0.12 ms, `/random` 0.13 ms,
  `/re` 0.15 ms, `/text` 1.7 ms, `/fib` (fib 20) 10.1 ms. The first request after startup about 5 ms.
- Memory (`Runtime.getHeapUsage` through the inspector): 3.7 MB used after startup, 3.8 MB after the first
  request; between 6 and 13 MB used (24 MB reserved) while repeating requests, without growing.
- Requests that wait (Http.send) let other requests run in the same isolate: each request needs a machine of its
  own (one shared machine made a waiting request hang).
