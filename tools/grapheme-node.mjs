// GraphemeBreakTest with the browser build's platform layer (Intl.Segmenter) under Node.js
import { readFileSync } from "node:fs";
const rana = await import(new URL("../rana/js/target/scala-3.10.1/rana-opt/main.js", import.meta.url));
const [ok, total, fails] = rana.graphemeCheck(readFileSync(new URL("../tests/unicode/GraphemeBreakTest.txt", import.meta.url), "utf8"));
console.log(`GraphemeBreakTest (Intl.Segmenter, Node ${process.version}, ICU ${process.versions.icu}, Unicode ${process.versions.unicode}): ${ok}/${total} passed`);
for (const f of fails.slice(0, 10)) console.log("  FAIL " + f.slice(0, 60));
