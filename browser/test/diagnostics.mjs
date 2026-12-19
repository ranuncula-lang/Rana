// The browser version's diagnostics contract (0.27, D65): a diagnostic has severity, message, from, to and a numeric code.
// The text is English only (0.27.1).
//   node browser/test/diagnostics.mjs DIST
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { fillVersion } from "./version.mjs";

const dist = resolve(process.argv[2] ?? "_build/browser-dist");
const { default: rana } = await import(pathToFileURL(resolve(dist, "rana.js")).href);
let fails = 0, total = 0;
const check = (name, ok, got) => {
  total++;
  if (!ok) fails++;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${ok ? "" : ` (${JSON.stringify(got)})`}`);
};
const keys = (d) => Object.keys(d).sort().join(",");
check("version and languageVersion", rana.version === fillVersion("{VERSION}") && rana.languageVersion === fillVersion("Ranuncula {LANGUAGE_VERSION} Beta") && rana.specVersion === undefined, [rana.version, rana.languageVersion]);
const prog = (body) => "project {\n  entry: Main.main,\n},\n" + body;
const bad = prog("not: \\(b Bool). b,\nmain: nothing,");

let r = rana.run(bad);
let e = r.diagnostics.find((d) => d.severity === "error"), w = r.diagnostics.find((d) => d.severity === "warning");
check("a diagnostic has code, from, message, severity, to", keys(e) === "code,from,message,severity,to" && keys(w) === keys(e), [keys(e), keys(w)]);
check("the text is English", e.code === "E0447" && e.message === "type error [E0447]: the name `nothing` is not defined", e);
check("warning code", w.code === "W0004" && w.message.startsWith("warning [W0004]: the name `not`"), w);
r = rana.check(bad);
check("check diagnostics", r.diagnostics.find((d) => d.severity === "error").message.startsWith("type error [E0447]"), r);
r = rana.test('t: Test.eq "a" 1 2,');
check("reason for a test failure", r.results[0].message === "a: actual 1, expected 2", r.results);
r = rana.run(prog("xs: Cons (+ 1 (List.sum xs)) Nil,\nmain: xs,"));
e = r.diagnostics.find((d) => d.severity === "error");
check("runtime failure code", r.exitCode === 3 && e.code === "R0004" && e.message.startsWith("runtime error [R0004]"), e);
r = rana.run(prog("main: 1,"), { lang: "ja" });
check("lang is not accepted (English text only)", r.value === "1", r);
r = rana.check("main: \uD800,");
e = r.diagnostics[0];
check("unpaired surrogate code", e.code === "E0607" && e.from === 6, e);
r = rana.check(`main: ${"(+ 1 ".repeat(100000)}0${")".repeat(100000)},`);
e = r.diagnostics[0];
check("nesting limit code", e.code === "E0601" && e.message.startsWith("syntax error [E0601]: implementation limit"), e);
// N113: E0616 is at the explicit Main; the first binding outside a namespace is in related
r = rana.check("x: 1,\ny: 2,\nMain: { z: 3, },");
e = r.diagnostics.find((d) => d.severity === "error");
check("related position of E0616", e.code === "E0616" && e.from === 12 && e.related?.length === 1 && e.related[0].from === 0 && e.related[0].to === 1
  && e.related[0].message === "the bindings outside a namespace begin here" && keys(e) === "code,from,message,related,severity,to", e);
// N121: the hint of S4 is a note (related) of the original error, which keeps its code
r = rana.check("type Rect: | Rect Num Num,\nr: Rect 1 1,");
e = r.diagnostics.find((d) => d.severity === "error");
check("S4 hint as a related note", e.code === "E0296" && e.related?.length === 1 && e.related[0].from === 27
  && e.related[0].message.startsWith("`r: Rect 1 1` is read as a type annotation") && e.related[0].message.endsWith("`r: (Rect 1 1)`"), e);
console.log(`diagnostics: ${total - fails}/${total} passed`);
if (fails) process.exit(1);
