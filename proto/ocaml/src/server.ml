(* A program whose entry is the handler of a server, `Request -> Eff {..} Response`: one request and its response. What
   listens and gives the requests is the host's part (host/serve.ml). *)
open Value

type request = { meth : string; url : string; headers : (string * string) list; body : string }
type response = { status : int; fields : (string * string) list; content : string }

let request_value r =
  let pair (k, v) = Rt.pair (done_ (Text k)) (done_ (Text v)) in
  Rt.con "Request" [ Text r.meth; Text r.url; Rt.list (List.map pair r.headers); Bytes r.body ]

let name_char = function
  | '0' .. '9' | 'A' .. 'Z' | 'a' .. 'z' | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' | '`'
  | '|' | '~' -> true
  | _ -> false

let response_of v =
  let f = Prims.fields (done_ v) in
  let status =
    match Eval.force f.(0) with
    | Int n when n >= 200 && n <= 599 -> n
    | n ->
      Diag.runtime_code "R0011"
        (Printf.sprintf "the status of the response is %s, not a whole number from 200 to 599" (Eval.display n))
  in
  let header t =
    let p = Prims.fields t in
    let k = Prims.txt p.(0) in
    let v = Prims.txt p.(1) in
    let invalid what = Diag.runtime_code "R0014" ("invalid response header: " ^ what) in
    if k = "" || not (String.for_all name_char k) then invalid (Printf.sprintf "invalid header name `%s`" k);
    if not (String.for_all (fun c -> c = '\t' || (c >= ' ' && c <= '~')) v) then
      invalid (Printf.sprintf "invalid value for header `%s`" k);
    (k, v)
  in
  let fields = List.map header (Eval.items f.(1)) in
  { status; fields; content = Prims.byt f.(2) }

(* the response that the computation f ends with, or the reason that there is none, for the log *)
let outcome f =
  let failed code msg = Error (Diag.render_runtime code msg) in
  match response_of (f ()) with
  | r -> Ok r
  | exception Rt.Entry_failed m -> Error ("failed: " ^ m)
  | exception Diag.Runtime (code, msg) -> failed code msg
  | exception Rt.Exit_code n -> failed "R0012" (Printf.sprintf "Io.exit %d cannot end a request" n)
  | exception (Stack_overflow | Eval.Too_deep | Eval.Need _ | Eval.Need_call _) -> failed "R0016" Driver.recursion_limit
  | exception Out_of_memory -> failed "R0001" "out of memory"

(* the handler of a program loaded with the mode Serve, compiled. The top-level values that requests have computed are
   kept *)
let handler (l : Driver.loaded) =
  let entry = match l.program.entry with Some (key, _) -> key | None -> Diag.internal "no entry" in
  let entry = Driver.session l entry in
  fun request ->
    outcome (fun () ->
        Eval.run_eff (done_ (Eval.apply (Eval.force entry) [| done_ (request_value request) |])) Io_base)
