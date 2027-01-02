// SPDX-License-Identifier: MPL-2.0. Rana, licensed under the Mozilla Public License 2.0; the notices of the
// software it contains are in THIRD-PARTY-NOTICES.txt (https://github.com/ranuncula-lang/Rana).
//
// The browser version of Rana (WebAssembly with WasmGC), an ES module:
//
//   import rana from "./rana.js";
//   const r = rana.run(source, { stdin: "", args: [], maxMemoryBytes: 256 * 1024 * 1024 });
//
// The default export has run, runAsync, check, test, tokenize, version and languageVersion, as that of the Scala version.
// Diagnostics are { severity, message, from, to, code } (code is a code such as E0402), with `related` for notes.
// Put rana_web.js and code-*.wasm in the same place. Needs WasmGC, tail calls and exnref (Node.js 24).
import api from "./rana_web.js";

// outside the contract: used by the tests to supply bytes instead of the module files of `extern`
export const __testing = { provide: (path, bytes) => api.provide(path, bytes) };

// unpaired surrogates in args and stdin are each replaced with one U+FFFD (reference "Io and input/output", N44).
// unpaired surrogates in the source are not replaced; Rana reports an error (reference "Source encoding", N43).
// only tokenize (highlighting) replaces them first so it does not stop (positions do not change)
const wf = (s) => {
  s = String(s ?? "");
  return typeof s.toWellFormed === "function" ? s.toWellFormed() : s.replace(/\p{Surrogate}/gu, "\uFFFD");
};

// an expression nested too deeply exhausts the stack of wasm (RangeError; InternalError in Firefox), which cannot be
// caught inside wasm; give E0601 (exit 2) when checking, or R0016 (exit 3) when evaluating
const overflow = (e) => {
  if (!(e instanceof RangeError || e?.name === "InternalError")) throw e;
  return api.wasInEval() ? { exitCode: 3, diagnostics: [{ ...api.recursionLimit }] } : { exitCode: 2, diagnostics: [{ ...api.nestingLimit }] };
};
const guard = (f, onLimit) => {
  try {
    return f();
  } catch (e) {
    return onLimit(overflow(e));
  }
};
const notRun = (limit) => ({ events: [], value: null, ...limit });
const given = (options) => ({
  stdin: wf(options.stdin),
  args: (options.args ?? []).map(wf),
  maxMemoryBytes: options.maxMemoryBytes,
});

// Http.send with fetch, which follows redirects. headers are [name, value, name, ...]
async function send(method, url, headers, body) {
  try {
    const pairs = Array.from({ length: headers.length / 2 }, (_, i) => [headers[2 * i], headers[2 * i + 1]]);
    const init = { method, headers: pairs, redirect: "follow" };
    if (body.length > 0 && method !== "GET" && method !== "HEAD") init.body = body;
    const r = await fetch(url, init);
    return { status: r.status, headers: [...r.headers].flat(), body: new Uint8Array(await r.arrayBuffer()) };
  } catch (e) {
    return {
      error: `${url}: the request failed (${e?.message ?? e}); the server may be unreachable, or may not allow requests from this page (CORS)`,
    };
  }
}

export default {
  run: (source, options = {}) => guard(() => api.run(String(source ?? ""), given(options)), notRun),
  // the same as run, as a Promise: the program may wait for the host (Http.send with fetch)
  runAsync: (source, options = {}) =>
    new Promise((resolve, reject) => {
      const step = (f) => {
        try {
          f();
        } catch (e) {
          try {
            resolve(notRun(overflow(e)));
          } catch (e) {
            reject(e);
          }
        }
      };
      const fetching = (method, url, headers, body, next) => {
        send(method, url, headers, body).then((r) => step(() => next(r)));
      };
      step(() => api.runWaiting(String(source ?? ""), given(options), fetching, resolve));
    }),
  check: (source) => guard(() => api.check(String(source ?? "")), ({ diagnostics }) => ({ diagnostics })),
  test: (source) => guard(() => api.test(String(source ?? "")), (limit) => ({ results: [], ...limit })),
  tokenize: (source) => api.tokenize(wf(source)),
  version: api.version,
  languageVersion: api.languageVersion,
};
