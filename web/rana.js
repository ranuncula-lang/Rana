// SPDX-License-Identifier: MPL-2.0. Rana, licensed under the Mozilla Public License 2.0; the notices of the
// software it contains are in THIRD-PARTY-NOTICES.txt (https://github.com/ranuncula-lang/Rana).
//
// The browser build of Rana (Scala.js, WebAssembly with WasmGC). Load it as an ES module; it keeps the contract of
// the OCaml rana's browser/rana.js:
//
//   import rana from "./rana.js";
//   const r = rana.run(source, { stdin: "", args: [], maxMemoryBytes: 256 * 1024 * 1024 });
//
// The default export has run, runAsync, check, test, tokenize, version and languageVersion.
// Diagnostics are { severity, message, from, to, code } (code is a code such as E0402), with `related` for notes.
// Put main.js, main.wasm and __loader.js (the Scala.js output) in the same place. The standard regex extension is
// built in. Needs WasmGC, tail calls, exnref and js-string builtins: Chrome 137, Firefox 134, Safari 26.2,
// Node.js 24.15 or later (README.md).
import * as api from "./main.js";

// outside the contract: used by the tests to supply bytes instead of #extern module files
export const __testing = { provide: (path, bytes) => api.provide(path, bytes) };

// unpaired surrogates in args and stdin are each replaced with one U+FFFD (reference "Io and input/output", N44).
// unpaired surrogates in the source are not replaced; Rana reports an error (reference "Source encoding", N43).
// only tokenize (highlighting) replaces them first so it does not stop (positions do not change)
const wf = (s) => {
  s = String(s ?? "");
  return typeof s.toWellFormed === "function" ? s.toWellFormed() : s;
};

// an expression nested too deeply exhausts the wasm stack and raises RangeError, which cannot be caught inside
// wasm; give the same diagnostic as the command (E0601)
const limit = () => [api.nestingLimit()];
const guard = (f, onLimit) => {
  try {
    return f();
  } catch (e) {
    if (e instanceof RangeError) return onLimit();
    throw e;
  }
};

export default {
  run: (source, options = {}) =>
    guard(
      () =>
        api.apiRun(String(source ?? ""), {
          stdin: wf(options.stdin),
          args: (options.args ?? []).map(wf),
          maxMemoryBytes: options.maxMemoryBytes,
        }),
      // an error of the check stage, so the exit code is 2 (D49)
      () => ({ events: [], exitCode: 2, value: null, diagnostics: limit() }),
    ),
  // the same as run, as a Promise: the program may wait for the host (Http.send with fetch)
  runAsync: (source, options = {}) =>
    api
      .apiRunAsync(String(source ?? ""), {
        stdin: wf(options.stdin),
        args: (options.args ?? []).map(wf),
        maxMemoryBytes: options.maxMemoryBytes,
      })
      .catch((e) => {
        if (e instanceof RangeError) return { events: [], exitCode: 2, value: null, diagnostics: limit() };
        throw e;
      }),
  check: (source) => guard(() => api.apiCheck(String(source ?? "")), () => ({ diagnostics: limit() })),
  test: (source) =>
    guard(() => api.apiTest(String(source ?? "")), () => ({ results: [], exitCode: 2, diagnostics: limit() })),
  tokenize: (source) => api.apiTokenize(wf(source)),
  version: api.version,
  languageVersion: api.languageVersion,
};
