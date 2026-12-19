// Check tokenize against tests/tokenize_cases.txt (browser version, Node.js). The native version is tests/tokenize_test.ml
//   node browser/test/tokenize.mjs DIST
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const dist = resolve(process.argv[2] ?? "_build/browser-dist");
const { default: rana } = await import(pathToFileURL(resolve(dist, "rana.js")).href);
const lines = readFileSync("tests/tokenize_cases.txt", "utf8").split("\n");
let total = 0, fails = 0;
for (let i = 0; i < lines.length; i++) {
  if (!lines[i].startsWith("== ")) continue;
  const name = lines[i];
  const src = lines[i + 1].replaceAll("<BOM>", "\uFEFF");
  const want = [];
  for (i += 2; i < lines.length && lines[i] !== "" && !lines[i].startsWith("== "); i++) want.push(lines[i]);
  i--;
  const got = rana.tokenize(src).map((t) => `${t.kind}\t${src.slice(t.from, t.to)}`);
  total++;
  if (JSON.stringify(got) === JSON.stringify(want)) console.log(`ok   ${name}`);
  else { fails++; console.log(`FAIL ${name}\n  expected ${want.join(" | ")}\n  actual   ${got.join(" | ")}`); }
}
console.log(`tokenize: ${total - fails}/${total} passed`);
process.exit(fails ? 1 : 0);
