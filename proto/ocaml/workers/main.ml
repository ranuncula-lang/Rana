(* The program of a Cloudflare Worker, for what `rana bundle` wrote (Bundle). It has neither the checker nor the prelude.

   Nothing may block in a Worker. Http.send leaves the evaluator by Machine.Waiting, whose continuation is a value, and
   Machine.resume goes on when fetch has the response; other requests are evaluated in between. host.mjs has the part in
   JavaScript. *)
open Js_of_ocaml
open Rana
open Rana_js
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

(* gives log the whole lines of what is written, without their ends; `flush` the rest *)
let lines log =
  let rest = Buffer.create 80 in
  let flush () = let s = Buffer.contents rest in Buffer.clear rest; ignore (U.fun_call log [| text s |]) in
  ( (fun s ->
      List.iteri (fun i part -> if i > 0 then flush (); Buffer.add_string rest part) (String.split_on_char '\n' s)),
    fun () -> if Buffer.length rest > 0 then flush () )

(* load PROGRAM MODULES: the function for one request, which calls finish with the response or the error *)
let load program modules =
  let entry = Bundle.read (of_bytes program) (fun name -> Js_engine.instances (field modules name)) in
  let handle fetch out err meth url headers body finish =
    let request = { Server.meth = Js.to_string meth; url = Js.to_string url; headers = pairs headers; body = of_bytes body } in
    let out, flush_out = lines out and err, flush_err = lines err in
    let rec go step =
      (* another request may have been evaluated since the last step of this one *)
      Rt.out := out;
      Rt.err := err;
      match step () with
      | exception Machine.Waiting (args, k) ->
        let meth, url, headers, body = Prims.http_request (Prims.fields args.(0)) in
        let next r = go (fun () -> Server.outcome (fun () -> Machine.resume k (Prims.http_result (fetched r)))) in
        ignore (U.fun_call fetch [| text meth; text url; flat headers; bytes body; U.inject (Js.wrap_callback next) |])
      | result ->
        flush_out ();
        flush_err ();
        let result =
          match result with
          | Ok (r : Server.response) -> [| ("status", U.inject r.status); ("headers", flat r.fields); ("body", bytes r.content) |]
          | Error why -> [| ("error", text (request.meth ^ " " ^ request.url ^ ": " ^ why)) |]
        in
        ignore (U.fun_call finish [| U.obj result |])
    in
    go (fun () -> Machine.reset (); Server.handle entry request)
  in
  U.inject (Js.wrap_callback handle)

let () =
  (* a Worker has 128 MB, and its host does not tell the size of the heap *)
  Rt.max_memory := 64e6;
  Machine.count_live := true;
  Machine.waits := true;
  Platform.bare := Some "Workers";
  Platform.now_ms := (fun () -> Js.to_float (U.meth_call (Js_engine.global "Date") "now" [||]));
  Platform.monotonic_ns :=
    (fun () -> Int64.of_float (Js.to_float (U.meth_call (Js_engine.global "performance") "now" [||]) *. 1e6));
  Platform.random_bytes :=
    (fun n ->
      let a = U.new_obj (Js_engine.global "Uint8Array") [| U.inject n |] in
      of_bytes (U.meth_call (Js_engine.global "crypto") "getRandomValues" [| a |]));
  (* given by host.mjs *)
  ignore (U.fun_call (Js_engine.global "__ranaReady") [| U.inject (Js.wrap_callback load) |])
