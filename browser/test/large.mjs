// Large-input tests (browser version, Node.js): stack use must not grow with the size of the input.
// The same tests for the native version are in tests/large_test.ml
//   node browser/test/large.mjs DIST
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const dist = resolve(process.argv[2] ?? "_build/browser-dist");
const { default: rana } = await import(pathToFileURL(resolve(dist, "rana.js")).href);
let fails = 0;
const report = (name, ok, detail) => {
  if (!ok) fails++;
  console.log(`${ok ? "ok  " : "FAIL"} ${name} (${detail})`);
};
const time = (f) => {
  const t = performance.now();
  try {
    return [f(), `${(performance.now() - t).toFixed(0)}ms`];
  } catch (e) {
    return [{ thrown: String(e) }, `${(performance.now() - t).toFixed(0)}ms`];
  }
};
const errs = (r) => (r.diagnostics ?? []).filter((d) => d.severity === "error").map((d) => d.message);
const n = 100000;
const range = (k, f) => Array.from({ length: k }, (_, i) => f(i));

const head = "project {\n  entry: Main.main,\n},\n";

// 1. The shape of the playground report: one binding and a comment per line. 100,000 lines
let src = head + range(n, (i) => `f${i}: \\x. + x 1, ; note 😀\n`).join("") + "main: f0 1,\n";
let [r, t] = time(() => rana.tokenize(src));
report("tokenize 100,000 lines", r.length === 10 * n + 13, `${r.length} tokens, ${t}`);
[r, t] = time(() => rana.check(src));
report("check 100,000 lines", !r.thrown && errs(r).length === 0, r.thrown ?? t);
[r, t] = time(() => rana.run(src));
report("run 100,000 lines", r.value === "2", r.thrown ?? `${r.value}, ${t}`);

// 2. [ ] and Array.of with 100,000 elements
const xs = range(n, String).join(" ");
src = `${head}xs: [${xs}],\nys: Array.of [${xs}],\nsum: \\(l List Num) (k Num). strict k (case l\n  | [] -> k\n  | [x ..r] -> sum r (+ k x)),\nmain: [(sum xs 0) (length ys)],\n`;
// (This test checks the stack. A value with 200,000 elements exceeds the default 256MB limit, so the limit is set to 1GB)
[r, t] = time(() => rana.run(src, { maxMemoryBytes: 1024 * 1024 * 1024 }));
report("[ ] and Array.of with 100,000 elements", r.value === "[4999950000 100000]", r.thrown ?? `${r.value ?? errs(r)}, ${t}`);

// 3. 20,000 namespaces
src = head + range(20000, (i) => `N${i}: {\n  v: ${i},\n},\n`).join("") + "main: N19999.v,\n";
[r, t] = time(() => rana.run(src));
report("20,000 namespaces", r.value === "19999", r.thrown ?? `${r.value ?? errs(r)}, ${t}`);

// 4. A string literal of 100,000 characters
src = `${head}main: length "${"あ".repeat(n)}",\n`;
[r, t] = time(() => rana.run(src));
report("a string of 100,000 characters", r.value === "100000", r.thrown ?? `${r.value ?? errs(r)}, ${t}`);

// 5. The nesting depth is an implementation limit: a stack overflow becomes a diagnostic (no exception is thrown). The instance is still usable afterwards
const limited = (r) => !r.thrown && (errs(r).length === 0 || errs(r)[0].includes("[E0601]"));
src = `${head}inc: \\(x Num). + x 1,\nmain: 0 ${"|> inc ".repeat(n)},\n`;
[r, t] = time(() => rana.check(src));
report("a |> chain of length 100,000 gives the limit diagnostic", limited(r), r.thrown ?? errs(r)[0] ?? "checked without error");
src = `${head}main: ${"(+ 1 ".repeat(n)}0${")".repeat(n)},\n`;
[r, t] = time(() => rana.run(src));
report("parentheses nested 100,000 deep give the limit diagnostic", limited(r) && r.exitCode === 2, r.thrown ?? errs(r)[0] ?? "checked without error");
[r, t] = time(() => rana.run(`${head}main: 1,\n`));
report("usable after hitting the limit", r.value === "1", r.thrown ?? String(r.value));

// 6. Lists with 1,000,000 elements (D46): List.* does not use stack in proportion to the list length.
//    Infinite lists built with List.iterate and List.take also work (a value has 1,000,000 elements, so the limit is set to 1GB)
for (const [name, e, want] of [
  ["length", "length xs", "1000000"],
  ["map", "length (map (\\(x Num). + x 1) xs)", "1000000"],
  ["fold", "fold (\\(a Num) (b Num). + a b) 0 xs", "500000500000"],
  ["List.sum", "List.sum xs", "500000500000"],
  ["reverse", "length (reverse xs)", "1000000"],
  ["List.sort", "List.head (List.sort (reverse xs))", "Some 1"],
  ["List.fold-right", "length (List.fold-right (\\(x Num) (r List Num). Cons x r) [] xs)", "1000000"],
  ["List.iterate and List.take", "List.sum (List.take 1000000 (List.iterate (\\(x Num). + x 1) 1))", "500000500000"],
]) {
  src = `${head}xs: List.range 1 1000000,\nmain: ${e},\n`;
  [r, t] = time(() => rana.run(src, { maxMemoryBytes: 1024 * 1024 * 1024 }));
  report(`${name} with 1,000,000 elements`, r.value === want, r.thrown ?? `${r.value ?? errs(r)}, ${t}`);
}

console.log(fails ? `large inputs: ${fails} failed` : "large inputs: all passed");
process.exit(fails ? 1 : 0);
