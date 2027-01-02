(* The program of a Cloudflare Worker, for what `rana bundle` wrote (Bundle). It has neither the checker nor the prelude.

   Nothing may block in a Worker. Http.send leaves the evaluator by Machine.Waiting, whose continuation is a value, and
   Machine.resume goes on when fetch has the response; other requests are evaluated in between. host.mjs has the part in
   JavaScript. *)
open Js_of_ocaml
open Rana
open Rana_js
open Js_host
module U = Js.Unsafe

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
    let finished result =
      flush_out ();
      flush_err ();
      let result =
        match result with
        | Ok (r : Server.response) -> [| ("status", U.inject r.status); ("headers", flat r.fields); ("body", bytes r.content) |]
        | Error why -> [| ("error", text (request.meth ^ " " ^ request.url ^ ": " ^ why)) |]
      in
      ignore (U.fun_call finish [| U.obj result |])
    in
    let rec go step =
      (* another request may have been evaluated since the last step of this one *)
      Rt.out := out;
      Rt.err := err;
      wait_or fetch ~again:(fun () rest -> go (fun () -> Server.outcome rest)) (fun () -> finished (step ()))
    in
    go (fun () -> Machine.reset (); Server.handle entry request)
  in
  U.inject (Js.wrap_callback handle)

let () =
  set "Workers";
  Rt.max_memory := 64e6; (* a Worker has 128 MB *)
  Machine.waits := true;
  (* given by host.mjs *)
  ignore (U.fun_call (global "__ranaReady") [| U.inject (Js.wrap_callback load) |])
