(* Http.send on Node.js, by its fetch. The evaluator does not stop for a Promise. So fetch runs in a worker thread, and
   this thread sleeps until it has the response (Atomics.wait, which the main thread of a browser and a Cloudflare
   Worker do not allow). Node.js 24 takes the proxy of the environment when NODE_USE_ENV_PROXY is set. The redirects are fetch's, and the certificates those of Node.js *)
open Js_of_ocaml
module U = Js.Unsafe

let source =
  {js|(function () {
  const { Worker, MessageChannel, receiveMessageOnPort } = require("node:worker_threads");
  function serve() {
    const { parentPort } = require("node:worker_threads");
    const own = ["connection", "content-length", "expect", "host", "upgrade", "transfer-encoding", "proxy-authorization"];
    const reason = (url, e) => {
      if (e.name === "TimeoutError") return "timeout";
      let c = e;
      while (c.cause) c = c.cause;
      // all the addresses of a host failed
      if (c.errors && c.errors.length) c = c.errors[0];
      const code = String(c.code || "");
      if (code === "ECONNREFUSED") return url + ": cannot connect";
      if (code === "ENOTFOUND" || code === "EAI_AGAIN") return url + ": the host name cannot be resolved";
      if (c.message === "redirect count exceeded") return url + ": more than 20 redirects";
      if (/CERT|SSL|TLS|SIGNATURE/.test(code)) return url + ": TLS: " + c.message;
      return url + ": " + c.message;
    };
    parentPort.on("message", async ({ done, port, method, url, headers, body, ms }) => {
      let r;
      try {
        if (!/^https?:/i.test(url)) throw new Error("not an http or https URL");
        headers = headers.filter(([k]) => !own.includes(k.toLowerCase()));
        // otherwise fetch asks for compressed bodies
        if (!headers.some(([k]) => k.toLowerCase() === "accept-encoding")) headers.push(["Accept-Encoding", "identity"]);
        if (!headers.some(([k]) => k.toLowerCase() === "user-agent")) headers.push(["User-Agent", "rana"]);
        const init = { method, headers, redirect: "follow", signal: AbortSignal.timeout(ms) };
        if (body.length > 0 && method !== "GET" && method !== "HEAD") init.body = new Blob([body]); // 307 after a Uint8Array fails in Node.js 24
        const res = await fetch(url, init);
        r = { status: res.status, headers: [...res.headers].flat().map((s) => s.trim()), body: new Uint8Array(await res.arrayBuffer()) };
      } catch (e) { r = { error: reason(url, e) }; }
      port.postMessage(r);
      Atomics.store(done, 0, 1);
      Atomics.notify(done, 0);
    });
  }
  let worker;
  return (method, url, flat, body, ms) => {
    if (!worker) { worker = new Worker("(" + serve + ")()", { eval: true, env: { ...process.env, NODE_USE_ENV_PROXY: "1" } }); worker.unref(); }
    const done = new Int32Array(new SharedArrayBuffer(4)), { port1, port2 } = new MessageChannel();
    const headers = [];
    for (let i = 0; i < flat.length; i += 2) headers.push([flat[i], flat[i + 1]]);
    worker.postMessage({ done, port: port2, method, url, headers, body, ms }, [port2]);
    Atomics.wait(done, 0, 0);
    const r = receiveMessageOnPort(port1).message;
    port1.close();
    return r;
  };
})()|js}

let send =
  let f = lazy (U.js_expr source) in
  fun meth url headers body ->
    let str s = U.inject (Js.string s) in
    let ms = match Option.bind (Rana.Platform.getenv "RANA_HTTP_TIMEOUT_MS") int_of_string_opt with Some n when n > 0 -> n | _ -> 30000 in
    let flat = List.concat_map (fun (k, v) -> [ str k; str v ]) headers in
    let r =
      U.fun_call (Lazy.force f)
        [| str meth; str url; U.inject (Js.array (Array.of_list flat));
           U.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string body)); U.inject ms |]
    in
    let get k = U.get r (Js.string k) in
    match Js.Optdef.to_option (get "error") with
    | Some e -> Error (Js.to_string e)
    | None ->
      let rec pairs = function k :: v :: l -> (Js.to_string k, Js.to_string v) :: pairs l | _ -> [] in
      Ok (get "status", pairs (Array.to_list (Js.to_array (get "headers"))), Bytes.to_string (Typed_array.Bytes.of_uint8Array (get "body")))
