// SPDX-License-Identifier: MPL-2.0. Rana, licensed under the Mozilla Public License 2.0; the notices of the
// software it contains are in THIRD-PARTY-NOTICES.txt (https://github.com/ranuncula-lang/Rana).
//
// The WebAssembly version of Rana for pages. Load it as an ES module:
//
//   import rana from "./rana.js";
//   const r = rana.run(source, { stdin: "", args: [], maxMemoryBytes: 256 * 1024 * 1024 });
//
// The default export has run, runAsync, check, test, tokenize, version and languageVersion, as before the Rust version.
// Diagnostics are { severity, message, from, to, code } (code is a code such as E0402), with `related` for notes.
// Places count UTF-16 units. rana_web.js and code-*.wasm have to be in the same folder.
import * as web from "./rana_web.js";

/** For tests: gives the bytes of the wasm modules that `extern` names. */
export const __testing = { provide: (path, bytes) => web.provided.set(path, bytes) };

// Text of a page can have unpaired surrogates, which UTF-8 cannot. In the source they are an error, and elsewhere each
// becomes U+FFFD, as TextEncoder does it.
const SURROGATE = /\p{Surrogate}/u;

function surrogateIn(source) {
  const from = source.search(SURROGATE);
  if (from < 0) return null;
  const code = source.charCodeAt(from).toString(16).toUpperCase();
  const message = `syntax error [E0607]: the source contains an unpaired surrogate (U+${code})`;
  return { severity: "error", message, from, to: from + 1, code: "E0607" };
}

const isStackOverflow = (e) => e instanceof RangeError || e?.name === "InternalError";

/** The error for an exception, which only a limit of the host or a mistake in Rana causes, and its exit code. */
function failure(e) {
  if (isStackOverflow(e)) return [2, web.about.tooDeep];
  const message = `runtime error [R0999]: internal error: ${e?.message ?? e}`;
  return [3, { severity: "error", message, from: 0, to: 0, code: "R0999" }];
}

/** Calls `f` with the source. `failed` makes the result from an exit code and an error. */
function guard(source, f, failed) {
  source = String(source ?? "");
  const error = surrogateIn(source);
  if (error) return failed(2, error);
  try {
    return f(source);
  } catch (e) {
    return failed(...failure(e));
  }
}

const failedRun = (exitCode, error) => ({ events: [], exitCode, value: null, diagnostics: [error] });

const runOptions = ({ stdin, args, maxMemoryBytes } = {}) => ({
  stdin: String(stdin ?? ""),
  args: (args ?? []).map(String),
  maxMemoryBytes: maxMemoryBytes ?? 256 * 1024 * 1024,
});

export default {
  run: (source, options) => guard(source, (s) => web.run(s, runOptions(options)), failedRun),
  // the same as run, as a Promise: the program may wait (Io.sleep)
  runAsync: async (source, options) => {
    const run = (s) => web.runAsync(s, runOptions(options)).catch((e) => failedRun(...failure(e)));
    return guard(source, run, failedRun);
  },
  check: (source) => guard(source, web.check, (_, error) => ({ diagnostics: [error] })),
  test: (source) => guard(source, web.test, (exitCode, error) => ({ results: [], exitCode, diagnostics: [error] })),
  tokenize: (source) => web.tokenize(String(source ?? "")),
  version: web.about.version,
  languageVersion: web.about.languageVersion,
};
