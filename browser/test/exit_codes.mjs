// exitCode of run in the browser version (D49): success 0, check-stage error 2, runtime failure 3, Io.exit n gives n (1 outside 0-255),
// a Fail left at the entry 1 (A78).
// The same tests for the native version are in tests/cli_test.ml
//   node browser/test/exit_codes.mjs DIST
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const dist = resolve(process.argv[2] ?? "_build/browser-dist");
const { default: rana } = await import(pathToFileURL(resolve(dist, "rana.js")).href);
let fails = 0, total = 0;
const prog = (body) => "project {\n  entry: Main.main,\n},\n" + body;
// passes the check (A35: a constructor application) but needs its own result when evaluated
const loop = 'xs: Cons (+ 1 (List.sum xs)) Nil,\n';
const TEST_CASES = [
  ["all passed gives 0", 't: Test.eq "a" 1 1,', 0],
  ["no tests gives 0", "main: 0,", 0],
  ["a failed test gives 1", 't: Test.eq "b" 1 2,\nu: Test.eq "a" 1 1,', 1],
  ["a check error gives 2", 't: Test.eq "c" 1 "a",', 2],
  ["a runtime failure during evaluation gives 3", loop + 't: Test.eq "d" xs [1],', 3],
  ["both a failure and a runtime failure give 3", loop + 'a: Test.eq "b" 1 2,\nt: Test.eq "d" xs [1],', 3],
];
for (const [name, src, want, events] of [
  ["normal exit", prog("main: 1,"), 0],
  ["no entry gives 2 (A14-5)", "main: 1,", 2],
  ["a syntax error gives 2", prog("main: (1,"), 2],
  ["a type error gives 2", prog('main: + 1 "a",'), 2],
  ["a non-exhaustive case gives 2", prog("main: case (Some 1)\n  | None -> 0,"), 2],
  ["an unreadable extension module gives 2", prog('f: Num -> Num\nf: extern "no_such.wasm" "f",\nmain: f 1,'), 2],
  ["a value that refers to itself without a constructor or a lambda gives 2 (A35)", prog("x: + x 1,\nmain: x,"), 2],
  ["a runtime failure (a value that needs its own result) gives 3", prog(loop + "main: xs,"), 3],
  ["Io.exit 5 gives 5", prog("main: Io.exit 5,"), 5],
  ["Io.exit 300 gives 1", prog("main: Io.exit 300,"), 1],
  // A78-1 (0.15): a Fail left at the entry gives 1, with failed: and its inspect form on the stream err
  ["a Fail left at the entry gives 1", prog('main: do {\n  Io.println "x",\n  Fail.fail (IoError "gone"),\n},'), 1,
    [{ stream: "out", text: "x\n" }, { stream: "err", text: 'failed: IoError "gone"\n' }]],
]) {
  total++;
  const r = rana.run(src);
  const ok = r.exitCode === want && (events === undefined || JSON.stringify(r.events) === JSON.stringify(events));
  if (!ok) fails++;
  console.log(`${ok ? "ok  " : "FAIL"} ${name} (exitCode ${r.exitCode})`);
}
// exitCode of running tests (D57): all passed (including no tests) 0, failure 1, check error 2, runtime failure during evaluation 3
for (const [name, src, want] of TEST_CASES) {
  total++;
  const r = rana.test(src);
  const ok = r.exitCode === want;
  if (!ok) fails++;
  console.log(`${ok ? "ok  " : "FAIL"} test: ${name} (exitCode ${r.exitCode})`);
}
console.log(`exit codes: ${total - fails}/${total} passed`);
if (fails) process.exit(1);
