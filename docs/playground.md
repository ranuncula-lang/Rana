# The Rust version of Rana in the playground

This is for the maintainers of [rana-playground](https://github.com/ranuncula-lang/rana-playground). It says what changes when
the playground takes the browser files of the Rust version instead of those of the Scala version (0.12 to 0.16).

## In short

- Replace the files and set the version. No code of the playground has to change.
- **Programs that use `Http` do not run yet.** Leave out the example "Http" (`id: "http"` in `src/examples.ts`) until they do.

This was tried with rana-playground `fe058f6`: its unit tests, its build, and the page itself in Chromium (run, check, test,
stop, the time limit, highlighting).

## The files

The names are the same, so `scripts/fetch-rana.mjs` works as it is.

| File | Content |
|---|---|
| `rana.js` | the ES module with the default export |
| `rana_web.js` | loads the `.wasm` file. It has its name as `"./code-<hash>.wasm"` |
| `code-<hash>.wasm` | Rana. `<hash>` is the first 20 hex digits of its SHA-256 |
| `LICENSE`, `THIRD-PARTY-NOTICES.txt` | as before |

There is no `regex.wasm`. All files have to be in one folder. A server should send `application/wasm` for the `.wasm` file, as
`public/_headers` says; it also loads with another type, but more slowly.

## What to change

1. In `public/rana-config.json`, set `ranaVersion` and `languageVersion` to those of the release. The page shows a warning if
   they are not those that the module has.
2. In `src/examples.ts`, leave out the example with `Http`.
3. In `scripts/verify-rana.mjs`, three checks fail:
   - The two checks of `Http` (the example, and `NetworkError` for a server that does not answer).
   - "受け止めていない Fail 効果は検査エラー": since version 0.15 a `Fail` that reaches the entry is no
     error of the check. The program ends with exit code 1. The Scala version 0.16.1 gives the same result.
4. If you like, change the text for old browsers in `src/browser-support.ts`. See "Browsers" below.

## What stays the same

`run`, `runAsync`, `check`, `test`, `tokenize`, `version` and `languageVersion`, their arguments and their results: see "Browser
version" in the [README](../README.md). Places count UTF-16 units. `Io.now`, `Io.monotonic`, `Io.utc-offset`, random numbers,
standard input and arguments work as before. Files, other programs and environment variables are not available, with the same
messages. `__testing.provide` gives modules for `extern`, as before.

## What is different

- **`Http`**: a program that sends a request ends with exit code 3 and the error `R0001` ("this version cannot do this yet:
  Http.send"), with `run` and with `runAsync`.
- **Browsers**: WasmGC, tail calls, exnref and the string builtins are not needed any more, so older browsers can work. Only
  Chromium and Node.js were tested. `missingFeatures` runs only after loading failed, so it does not get in the way, but
  its list no longer says what Rana needs.
- **Memory**: `maxMemoryBytes` limits the values and the stack of the program, and is exact also in a Worker. The Scala version
  could only estimate it there. The memory for the check is not counted.
- **Recursion without end** ends with `R0016` when the stack has a quarter of `maxMemoryBytes`, at most 256 MiB.
- **Exceptions**: `run`, `check` and `test` throw nothing. A mistake in Rana itself gives the error `R0999`, and the next call
  works again.
- **Exports of `rana_web.js`**: they are for `rana.js` only and have changed. `run`, `graphemes`, `graphemeCheck`, `workerLoad` and
  `workerHandle` of the Scala version are not there.
- What differs in the language itself is in [rust-differences.md](rust-differences.md).

## Size and speed

Measured with Node.js 24 on the same computer, against the files of release 0.16.1.

| | Scala 0.16.1 | Rust |
|---|---:|---:|
| `.wasm` file | 2,905,972 bytes | 3,213,210 bytes |
| `.wasm` file with `gzip -9` | 994,162 bytes | 1,036,512 bytes |
| Loading | 43 ms | 16 ms |
| First `run` | 52 ms | 32 ms |
| Next `run` | 8.6 ms | 1.3 ms |

Most programs run faster too: `List.sort` of 1,000,000 numbers takes 1.1 s instead of 4.9 s. `Map.insert` of 300,000 numbers takes about 1 s in both.

## How to build the files

```bash
cd rust
cargo build --release -p rana-web --target wasm32-unknown-unknown
tools/dist-browser.sh ../dist/browser
tools/test-browser.sh ../dist/browser
```
