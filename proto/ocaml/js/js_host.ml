(* Values of JavaScript, and what a JavaScript host without files or processes gives. *)
open Js_of_ocaml
open Rana
module U = Js.Unsafe

let global = Js_engine.global
let text s = U.inject (Js.string s)
let bytes s = U.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string s))
let of_bytes a = Bytes.to_string (Typed_array.Bytes.of_uint8Array a)
let field r k = U.get r (Js.string k)
let array l = U.inject (Js.array (Array.of_list l))

(* pairs of texts in one array: a name, its value, the next name *)
let flat l = array (List.concat_map (fun (k, v) -> [ text k; text v ]) l)

let pairs a =
  let rec go = function k :: v :: l -> (Js.to_string k, Js.to_string v) :: go l | _ -> [] in
  go (Array.to_list (Js.to_array a))

(* what fetch gave, in the form of Platform.http_send *)
let fetched r =
  match Js.Optdef.to_option (field r "error") with
  | Some e -> Error (Js.to_string e)
  | None -> Ok (field r "status", pairs (field r "headers"), of_bytes (field r "body"))

(* evaluates step (). Where that waits for Http.send (Machine.waits), fetch gets the request and a function that takes
   the response, and the evaluation goes on with what is then left to do by `again ()`, which is called before *)
let wait_or fetch ~again step =
  try step ()
  with Machine.Waiting (args, k) ->
    let meth, url, headers, body = Prims.http_request (Prims.fields args.(0)) in
    let again = again () in
    let next r = again (fun () -> Machine.resume k (Prims.http_result (fetched r))) in
    ignore (U.fun_call fetch [| text meth; text url; flat headers; bytes body; U.inject (Js.wrap_callback next) |])

let set name =
  (* the host does not tell the size of the heap (or, as Chrome, not in a Worker) *)
  Machine.count_live := true;
  Platform.bare := Some name;
  Platform.now_ms := (fun () -> Js.to_float (U.meth_call (global "Date") "now" [||]));
  Platform.monotonic_ns := (fun () -> Int64.of_float (Js.to_float (U.meth_call (global "performance") "now" [||]) *. 1e6));
  Platform.random_bytes :=
    (fun n ->
      let a = U.new_obj (global "Uint8Array") [| U.inject n |] in
      of_bytes (U.meth_call (global "crypto") "getRandomValues" [| a |]))
