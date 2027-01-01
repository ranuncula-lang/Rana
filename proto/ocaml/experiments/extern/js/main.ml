(* The WASM version on Node.js. *)
open Js_of_ocaml
open Rana_js
module U = Js.Unsafe

let global n = U.get U.global (Js.string n)

let () =
  Rana.Wasm_host.engine := Some Js_engine.engine;
  Rana_host.Host.set ();
  Rana.Platform.http_send := Http_fetch.send;
  Rana.Platform.environment :=
    (fun () ->
      let e = U.meth_call (global "Object") "entries" [| U.get (global "process") (Js.string "env") |] in
      Array.map (fun kv -> Js.to_string (U.meth_call kv "join" [| U.inject (Js.string "=") |])) (Js.to_array e));
  let v8 = U.fun_call (U.js_expr "require") [| U.inject (Js.string "v8") |] in
  let gc = lazy (
    ignore (U.meth_call v8 "setFlagsFromString" [| U.inject (Js.string "--expose-gc") |]);
    U.meth_call (U.fun_call (U.js_expr "require") [| U.inject (Js.string "vm") |]) "runInNewContext" [| U.inject (Js.string "gc") |]) in
  Rana.Rt.host_heap := Some (fun ~collect ->
    if collect then ignore (U.fun_call (Lazy.force gc) [||]);
    Js.float_of_number (U.get (U.meth_call v8 "getHeapStatistics" [||]) (Js.string "used_heap_size")));
  Rana.Rt.host_limit := 0.5 *. Js.float_of_number (U.get (U.meth_call v8 "getHeapStatistics" [||]) (Js.string "heap_size_limit"));
  Rana.Cli.main ()
