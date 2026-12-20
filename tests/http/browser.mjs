// The browser build's Http.send (A72-4, fetch) under Node.js, with the files of a release (DIST) and
// tests/http/server.mjs on 127.0.0.1:18788. usage: node tests/http/browser.mjs DIST
import { pathToFileURL } from "node:url";
import { resolve } from "node:path";

const rana = (await import(pathToFileURL(resolve(process.argv[2], "rana.js")).href)).default;
let failed = 0;
const check = (name, ok, got) => { console.log(`${ok ? "ok  " : "FAIL"} ${name}${ok ? "" : ": " + JSON.stringify(got)}`); if (!ok) failed++; };
const out = (r) => r.events.filter((e) => e.stream === "out").map((e) => e.text).join("");

const program = `project { entry: Main.main, },
try: Eff {(Fail Error) ..r} Text -> Eff {..r} Text,
try: Fail.catch (\\e. inspect e),
utf8: \\b. case Bytes.to-text b
  | Ok t -> t
  | Err _ -> "?",
main: do {
  a <- try (Http.get-text "http://127.0.0.1:18788/data.txt"), Io.print a,
  b <- try (Http.get-text "http://127.0.0.1:18788/redirect/3"), Io.print b,
  c <- try (Http.get-text "http://127.0.0.1:18788/status/404"), Io.println c,
  rr <- Http.send (Request "PUT" "http://127.0.0.1:18788/echo" [(Pair "X-A" "1")] (Bytes.of-text "put body")),
  r <- pure (case rr
    | Ok x -> x
    | Err _ -> Response 0 [] (Bytes.of [])),
  x <- pure (inspect (Http.header "x-test" (Response.headers r))),
  Io.print "\\(Response.status r) \\(x) \\(utf8 (Response.body r))",
  d <- try (Http.get-text "http://127.0.0.1:1/"), Io.println d,
},`;
const r = await rana.runAsync(program);
const lines = out(r).split("\n");
check("runAsync exit code", r.exitCode === 0, r);
check("Http.get-text", lines[0] === "data from the server", lines[0]);
check("redirects (fetch's)", lines[1] === "data from the server", lines[1]);
check("HttpStatus", lines[2] === "HttpStatus 404", lines[2]);
check("Http.send with a method, a header and a body", lines[3]?.startsWith('200 Some "yes" PUT /echo x-a=1 body=put body'), lines[3]);
check("NetworkError names CORS", /^NetworkError "http:\/\/127\.0\.0\.1:1\/: the request failed \(.*\); the server may be unreachable, or may not allow requests from this page \(CORS\)"$/.test(lines[4]), lines);

const sync = rana.run(program);
check("run (not a Promise) cannot wait for fetch", sync.exitCode === 3 && sync.diagnostics.some((d) => /cannot wait/.test(d.message)), sync.diagnostics);

const server = `Main: { handler: \\req. pure (Response 200 [] (Bytes.of-text "hi")), },\nproject { entry: Main.handler, },`;
const s = await rana.runAsync(server);
check("a server's entry is E0573", s.exitCode === 2 && s.diagnostics.some((d) => d.code === "E0573"), s.diagnostics);
console.log(failed === 0 ? "browser http: all passed" : `browser http: ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
