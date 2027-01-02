(* The browser version: what rana.js exports (`run`, `check`, `test`, `tokenize`, for the playground). There is one source,
   `main.rana`. Positions in the results are UTF-16 code units from its start. loader.mjs starts this program and
   takes the functions; rana.js is the interface.

   An expression nested too deeply overflows the stack of the engine, and OCaml cannot catch that in WASM: rana.js does.
   So nothing here may rely on being left in an orderly way. *)
open Js_of_ocaml
open Rana
open Rana_js
open Js_host
module U = Js.Unsafe

let source_name = "main.rana"
let num n = U.inject (Js.number_of_float (float_of_int n))
let callback f = U.inject (Js.wrap_callback f)

(* ---- the positions of a source ---- *)
type source = {
  cps : int array;
  units : int array Lazy.t;            (* the offset in UTF-16 of each code point *)
  ends : (int, int) Hashtbl.t Lazy.t;  (* where the token that starts at an offset ends *)
}

let source cps =
  let units =
    lazy
      (let u = ref 0 in
       let a = Array.map (fun c -> let at = !u in u := at + (if c >= 0x10000 then 2 else 1); at) cps in
       Array.append a [| !u |])
  in
  let ends =
    lazy
      (let h = Hashtbl.create 1024 in
       List.iter (fun (a, b, _) -> Hashtbl.replace h a b) (Highlight.tokenize cps);
       h)
  in
  { cps; units; ends }

let unit s off = num (Lazy.force s.units).(max 0 (min off (Array.length s.cps)))

let range s off =
  let n = Array.length s.cps in
  let stop = if off >= n then n else try Hashtbl.find (Lazy.force s.ends) off with Not_found -> off + 1 in
  [ ("from", unit s off); ("to", unit s stop) ]

(* ---- diagnostics ---- *)
let diagnostic ?(extra = []) severity kind code msg range =
  let message = Printf.sprintf "%s [%s]: %s" (Diag.kind_text kind) code (Diag.escape msg) in
  U.obj (Array.of_list ((("severity", text severity) :: ("message", text message) :: range) @ (("code", text code) :: extra)))

let nowhere = [ ("from", num 0); ("to", num 0) ]
let here (p : Source.pos) = p.src.name = source_name
let warnings s = List.map (fun (w : Diag.warn) ->
  diagnostic "warning" Warning w.wcode w.wmsg (if here w.wpos then range s w.wpos.off else nowhere))

let error s (e : Diag.err) =
  let extra =
    match List.filter (fun (p, _) -> here p) e.related with
    | [] -> []
    | l -> [ ("related", array (List.map (fun ((p : Source.pos), note) -> U.obj (Array.of_list (range s p.off @ [ ("message", text (Diag.escape note)) ]))) l)) ]
  in
  diagnostic ~extra "error" e.kind e.code e.msg (match e.pos with Some p when here p -> range s p.off | _ -> nowhere)

let runtime code msg = diagnostic "error" Run code msg nowhere

(* an unpaired surrogate in the source, which UTF-8 cannot hold *)
let surrogate (src : Js.js_string Js.t) =
  match U.meth_call src "search" [| U.js_expr "/\\p{Surrogate}/u" |] with
  | -1 -> None
  | i ->
    let c : int = U.meth_call src "charCodeAt" [| num i |] in
    Some
      (diagnostic "error" Syntax "E0607" (Printf.sprintf "the source contains an unpaired surrogate (U+%04X)" c)
         [ ("from", num i); ("to", num (i + 1)) ])

(* ---- running ---- *)

(* whether the program is being evaluated: what an overflow of the stack means *)
let in_eval = ref false
let null = U.inject Js.null

(* the exit code, the text of a value and the error that end a run *)
let ending = function
  | Driver.Shown v -> (0, text v, [])
  | Ran -> (0, null, [])

(* f () with what each failure means. s is the source, and warned the warnings of a program that was checked *)
let outcome s warned f =
  let failed code l = (code, null, warnings s !warned @ l) in
  match f () with
  | code, value, l -> in_eval := false; (code, value, warnings s !warned @ l)
  | exception (Machine.Waiting _ as e) -> raise e
  | exception e -> (
    in_eval := false;
    match e with
    | Diag.Error e -> (2, null, warnings s e.warnings @ [ error s e ])
    | Diag.Runtime (code, msg) -> failed 3 [ runtime code msg ]
    | Rt.Exit_code n -> failed n []
    | Rt.Entry_failed m -> !Rt.err ("failed: " ^ m ^ "\n"); failed 1 []
    | Stack_overflow -> failed 3 [ runtime "R0016" Rt.recursion_limit ]
    | Out_of_memory -> failed 3 [ runtime "R0001" "out of memory" ]
    | e -> failed 3 [ runtime "R0999" ("internal error: " ^ Printexc.to_string e) ])

let default_memory = 268435456.

(* the state that evaluation uses, for a run that is to go on after others *)
let save () =
  let ctors = Hashtbl.fold (fun k c l -> (k, c) :: l) Rt.ctors [] in
  let out = !Rt.out and err = !Rt.err and line = !Rt.read_line and all = !Rt.read_all and args = !Rt.args in
  let memory = !Rt.max_memory and globals = !Machine.globals and specs = Hashtbl.copy Extern.specs in
  fun () ->
    Rt.set_ctors ctors;
    Rt.out := out; Rt.err := err; Rt.read_line := line; Rt.read_all := all; Rt.args := args;
    Rt.max_memory := memory;
    Machine.globals := globals;
    Hashtbl.reset Extern.specs;
    Hashtbl.iter (Hashtbl.replace Extern.specs) specs

let option options k = Option.bind (Js.Optdef.to_option options) (fun o -> Js.Opt.to_option (U.get o (Js.string k)))

(* gives finish the result of a run; where fetch is given, the program may wait for it *)
let run src options fetch finish =
  let events = array [] in
  let result (code, value, l) =
    ignore
      (U.fun_call finish
         [| U.obj [| ("events", U.inject events); ("exitCode", num code); ("value", value); ("diagnostics", array l) |] |])
  in
  match surrogate src with
  | Some d -> result (2, null, [ d ])
  | None ->
    let src = Js.to_string src in
    let s = source (Cp.array src) and warned = ref [] in
    let event stream t = ignore (U.meth_call events "push" [| U.obj [| ("stream", text stream); ("text", text t) |] |]) in
    let rec go step =
      wait_or fetch step ~again:(fun () ->
          let restore = save () in
          in_eval := false;
          fun rest -> restore (); in_eval := true; go (fun () -> result (outcome s warned (fun () -> ignore (rest ()); ending Ran))))
    in
    let first () =
      Machine.reset ();
      let l = Driver.load [ (source_name, src) ] "." Run in
      warned := l.warnings;
      Rt.out := event "out";
      Rt.err := event "err";
      Rt.set_input (match option options "stdin" with Some t -> Js.to_string t | None -> "");
      Rt.args := (match option options "args" with Some a -> List.map Js.to_string (Array.to_list (Js.to_array a)) | None -> []);
      Rt.max_memory := Float.max 0. (match option options "maxMemoryBytes" with Some n -> Js.float_of_number n | None -> default_memory);
      in_eval := true;
      ending (if l.program.entry = None then Ran else Driver.run_entry l)
    in
    go (fun () -> result (outcome s warned first))

(* the same for `check` and `test`: their results do not wait *)
let checked src finish f =
  match surrogate src with
  | Some d -> finish 2 [ d ]
  | None ->
    let src = Js.to_string src in
    let s = source (Cp.array src) and warned = ref [] in
    let code, _, l =
      outcome s warned (fun () ->
          Machine.reset ();
          let code = f [ (source_name, src) ] warned in
          (code, null, []))
    in
    finish code l

let check src =
  checked src (fun _ l -> U.obj [| ("diagnostics", array l) |]) (fun sources warned ->
      warned := (Driver.load sources "." Check).warnings; 0)

let test src =
  let results = ref [] in
  let result (r : Driver.test_result) = U.obj [| ("name", text r.tname); ("pass", U.inject (Js.bool r.passed)); ("message", text r.reason) |] in
  checked src
    (fun code l -> U.obj [| ("results", array (List.map result !results)); ("exitCode", num code); ("diagnostics", array l) |])
    (fun sources warned ->
      let l = Driver.load sources "." Test in
      warned := l.warnings;
      Rt.out := ignore;
      Rt.err := ignore;
      Rt.set_input "";
      Rt.args := [];
      Rt.max_memory := default_memory;
      in_eval := true;
      results := Driver.run_tests l;
      if List.exists (fun (r : Driver.test_result) -> r.crashed) !results then 3
      else if List.for_all (fun (r : Driver.test_result) -> r.passed) !results then 0
      else 1)

let tokenize src =
  let s = source (Cp.array (Js.to_string src)) in
  array (List.map (fun (a, b, k) -> U.obj [| ("from", unit s a); ("to", unit s b); ("kind", text k) |]) (Highlight.tokenize s.cps))

(* ---- the modules of `extern` and the start ---- *)
let engine bytes =
  match (Wasm_host.scan bytes).imports with
  | (m, n) :: _ -> raise (Wasm_host.Bad (Printf.sprintf "the browser version cannot use modules with imports such as WASI (import: %s.%s)" m n))
  | [] -> Js_engine.engine bytes

let () =
  set "the browser version";
  Wasm_host.engine := Some engine;
  Platform.utc_offset_minutes :=
    (fun () -> int_of_float (Float.floor (-.Js.to_float (U.meth_call (U.new_obj (global "Date") [||]) "getTimezoneOffset" [||]))));
  Platform.http_send := (fun _ _ _ _ -> Diag.runtime "a host operation that finishes later was started where the run cannot wait");
  let run_now src options =
    Machine.waits := false;
    let r = ref null in
    run src options null (callback (fun x -> r := x));
    !r
  in
  let run_waiting src options fetch finish = Machine.waits := true; run src options fetch finish in
  let provide path b = Hashtbl.replace Platform.provided (Js.to_string path) (of_bytes b) in
  ignore
    (U.fun_call (global "__ranaReady")
       [| U.obj
            [| ("version", text Driver.version); ("languageVersion", text Driver.language_label); ("run", callback run_now);
               ("runWaiting", callback run_waiting); ("check", callback check); ("test", callback test);
               ("tokenize", callback tokenize); ("provide", callback provide);
               ("wasInEval", callback (fun () -> let r = !in_eval in in_eval := false; Js.bool r));
               ("nestingLimit", diagnostic "error" Syntax "E0601" Driver.nesting_limit nowhere);
               ("recursionLimit", runtime "R0016" Rt.recursion_limit) |] |])
