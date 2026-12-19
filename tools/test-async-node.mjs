// The browser build under Node.js: fetch against a local HTTP server, without JSPI.
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
const rana = await import(new URL("../rana/js/target/scala-3.10.1/rana-opt/main.js", import.meta.url));
const srv = createServer((req, res) => {
  const files = { "/data.txt": "hello from the server", "/n.txt": "abcd" };
  if (files[req.url]) { setTimeout(() => res.end(files[req.url]), 30); } else { res.statusCode = 404; res.end("no"); }
}).listen(8765, "127.0.0.1");
let ticks = 0;
const timer = setInterval(() => ticks++, 1); // shows that the JS event loop ran while the program waited
const out = [];
const file = new URL("../tests/async/fetch.rncl", import.meta.url).pathname;
const code = await rana.run("fetch.rncl", readFileSync(file, "utf8"), (s) => out.push(s), (s) => out.push("ERR " + s), { internal: true });
clearInterval(timer); srv.close();
process.stdout.write(out.join(""));
console.log(`exit ${code}, event loop ticks while running: ${ticks}`);
