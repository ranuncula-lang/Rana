(* Http.send in a Cloudflare Worker, where nothing may block, in two ways:
   - jspi: the JavaScript function that fetches returns a Promise, and the engine suspends the whole stack of wasm until
     it is there (WebAssembly.Suspending and promising, set up in host.mjs);
   - resume: the evaluator, whose continuation is a value, leaves by Machine.Waiting and goes on with Machine.resume. *)
open Js_of_ocaml
open Rana
module U = Js.Unsafe

let text s = U.inject (Js.string s)
let bytes s = U.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string s))
let of_bytes a = Bytes.to_string (Typed_array.Bytes.of_uint8Array a)
let field r k = U.get r (Js.string k)
let flat l = U.inject (Js.array (Array.of_list (List.concat_map (fun (k, v) -> [ text k; text v ]) l)))

let pairs a =
  let rec go = function k :: v :: l -> (Js.to_string k, Js.to_string v) :: go l | _ -> [] in
  go (Array.to_list (Js.to_array a))

(* what fetch gave, in the form of Platform.http_send *)
let fetched r =
  match Js.Optdef.to_option (field r "error") with
  | Some e -> Error (Js.to_string e)
  | None -> Ok (field r "status", pairs (field r "headers"), of_bytes (field r "body"))

external suspend : U.any -> U.any -> U.any -> U.any -> U.any = "rana_fetch" (* wait.wat *)

(* The stacks of other requests run while this one is suspended, and change the state that the evaluator and the output
   keep outside the stack *)
let send_jspi meth url headers body =
  let nested = !Eval.nested and outer = !Eval.outer and caller = !Eval.caller and calls = !Eval.calls in
  let replay = !Eval.replay and out = !Rt.out and err = !Rt.err in
  let r = suspend (text meth) (text url) (flat headers) (bytes body) in
  Eval.nested := nested; Eval.outer := outer; Eval.caller := caller; Eval.calls := calls; Eval.replay := replay;
  Rt.out := out; Rt.err := err;
  fetched r

let load source fetch =
  let handler =
    try Server.handle (Driver.entry (Driver.load [ ("app.rana", Js.to_string source) ] "." Serve))
    with Diag.Error e -> failwith (Diag.render_err e)
  in
  let request meth url headers body = { Server.meth = Js.to_string meth; url = Js.to_string url; headers = pairs headers; body = of_bytes body } in
  let result = function
    | Ok (r : Server.response) -> U.obj [| ("status", U.inject r.status); ("headers", flat r.fields); ("body", bytes r.content) |]
    | Error why -> U.obj [| ("error", text why) |]
  in
  let output log = Rt.out := (fun s -> ignore (U.fun_call log [| text s |])); Rt.err := !Rt.out in
  let jspi log meth url headers body =
    output log;
    Machine.waits := false;
    result (handler (request meth url headers body))
  in
  let resume log meth url headers body finish =
    let rec go f =
      output log;
      Machine.waits := true;
      match f () with
      | r -> ignore (U.fun_call finish [| result r |])
      | exception Machine.Waiting (args, k) ->
        let meth, url, headers, body = Prims.http_request (Prims.fields args.(0)) in
        let next r = go (fun () -> Server.outcome (fun () -> Machine.resume k (Prims.http_result (fetched r)))) in
        ignore (U.fun_call fetch [| text meth; text url; flat headers; bytes body; U.inject (Js.wrap_callback next) |])
    in
    go (fun () -> handler (request meth url headers body))
  in
  U.obj [| ("jspi", U.inject (Js.wrap_callback jspi)); ("resume", U.inject (Js.wrap_callback resume)) |]

let () =
  Rt.max_memory := 64e6;
  Machine.count_live := true;
  Rana_host.Host.set ();
  Platform.http_send := send_jspi;
  ignore (U.fun_call (U.get U.global (Js.string "__ranaReady")) [| U.inject (Js.wrap_callback load) |])
