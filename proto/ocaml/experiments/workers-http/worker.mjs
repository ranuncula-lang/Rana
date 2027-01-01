import { hasJspi, ready, withJspi } from "./host.mjs";
import "./rana.js";
import source from "./app.rana.txt";

const pairs = (flat) => Array.from({ length: flat.length / 2 }, (_, i) => [flat[2 * i], flat[2 * i + 1]]);

async function send(method, url, headers, body) {
  try {
    const init = { method, headers: pairs(headers) };
    if (body.length > 0 && method !== "GET" && method !== "HEAD") init.body = body;
    const r = await fetch(url, init);
    return { status: r.status, headers: [...r.headers].flat(), body: new Uint8Array(await r.arrayBuffer()) };
  } catch (e) {
    return { error: `${url}: ${e.message}` };
  }
}
globalThis.__ranaFetch = send;

const handler = (await ready)(source, (method, url, headers, body, next) => { send(method, url, headers, body).then(next); });

export default {
  async fetch(request) {
    const url = new URL(request.url);
    const [, way, path] = url.pathname.match(/^\/(\w+)(\/.*)$/) ?? [];
    if (path === "/has") return new Response(`${hasJspi}\n`);
    if (way !== "jspi" && way !== "resume") return new Response("not found\n", { status: 404 });
    const log = (s) => console.log(`${way} ${s.trimEnd()}`);
    const args = [log, request.method, path + url.search, [...request.headers].flat(), new Uint8Array(await request.arrayBuffer())];
    const r = way === "jspi" ? await withJspi(handler.jspi, ...args) : await new Promise((done) => handler.resume(...args, done));
    if (r.error !== undefined) {
      console.error(`${request.method} ${path}: ${r.error}`);
      return new Response("Internal Server Error\n", { status: 500 });
    }
    return new Response(r.body, { status: r.status, headers: pairs(r.headers) });
  },
};
