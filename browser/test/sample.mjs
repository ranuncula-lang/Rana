// Run the appendix sample (examples/sample) in the browser version and check that it prints 245.
// The browser version receives only one source, so lib.rncl and main.rncl are joined and passed together
// (both consist only of namespaces `Name: { },` and `project { },`, so joining them does not change the meaning).
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
const [dist, dir] = process.argv.slice(2).map((p) => resolve(p));
const { default: rana } = await import(pathToFileURL(join(dist, "rana.js")).href);
const src = ["lib.rncl", "main.rncl"].map((f) => readFileSync(join(dir, f), "utf8")).join("\n");
const r = rana.run(src);
console.log(`appendix sample: ${r.value} (exitCode ${r.exitCode}${r.diagnostics.length ? ", " + JSON.stringify(r.diagnostics) : ""})`);
process.exit(r.value === "245" ? 0 : 1);
