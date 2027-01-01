(* The REPL, `rana -e` and `rana test -e`. A port of rana.tools.Repl of the Scala implementation.

   Each input is read as a source of its own, whose loose bindings are the namespace Main.
   - An input of definitions is remembered for later inputs (the `,` after the last one may be left out). Redefining a
     name drops the earlier input that defined it.
   - Anything else is an expression: it becomes the entry `Main.repl-input`, is evaluated and shown with inspect (run if
     its type is Io).
   - Several lines are one input only while a bracket, a string or an interpolation `\(` is open.
   - An input is parsed on its own before it is wrapped, so it cannot close or break the wrapping; diagnostics point
     into the text the user wrote. *)
open Syntax

exception Quit (* :quit *)

let entry_name = "repl-input"
let source text = Source.make "<repl>" text

(* the offsets of the innermost bracket, string or interpolation left open, and of the first closing bracket without a
   match *)
let scan_brackets text =
  let cps = Cp.array text in
  let n = Array.length cps in
  let unmatched = ref None in
  let rec line_end i = if i < n && cps.(i) <> 10 then line_end (i + 1) else i in
  let rec go i stack =
    if i >= n then (match stack with [] -> None | (_, off) :: _ -> Some off)
    else
      match (stack, cps.(i)) with
      | (`String, _) :: _, 92 -> go (i + 2) (if i + 1 < n && cps.(i + 1) = 40 then (`Bracket, i) :: stack else stack)
      | (`String, _) :: rest, 34 -> go (i + 1) rest
      | (`String, _) :: _, _ -> go (i + 1) stack
      | _, 34 -> go (i + 1) ((`String, i) :: stack)
      | _, 59 -> go (line_end i) stack
      | _, (40 | 91 | 123) -> go (i + 1) ((`Bracket, i) :: stack)
      | _ :: rest, (41 | 93 | 125) -> go (i + 1) rest
      | [], (41 | 93 | 125) ->
        if !unmatched = None then unmatched := Some i;
        go (i + 1) []
      | _ -> go (i + 1) stack
  in
  let open_ = go 0 [] in
  (open_, !unmatched)

let input_open text = fst (scan_brackets text) <> None

(* the last token before the end; None also if the input cannot be read into tokens *)
let last_token input =
  match Lexer.tokenize (source input) with
  | exception Diag.Error _ -> None
  | toks -> if Array.length toks > 1 then Some toks.(Array.length toks - 2) else None

(* `,` after the last item, on a new line so that a comment at the end does not hide it *)
let with_comma input =
  match last_token input with
  | Some { tok = Comma; _ } -> input
  | None when String.trim input = "" -> input
  | _ -> input ^ "\n,"

let without_comma input =
  match last_token input with
  | Some { tok = Comma; pos; _ } -> Source.slice pos.src 0 pos.off
  | _ -> input

type kind = Invalid of Diag.err | Expr | Defs of string list | Empty

let syntax_error ?pos code msg : Diag.err = { kind = Syntax; code; msg; pos; related = []; warnings = [] }

let parse ?exprs src =
  try Driver.parse ?exprs src with Stack_overflow -> Diag.fail Diag.Syntax "E0601" Driver.nesting_limit None

(* what an input is, read on its own before anything is wrapped around it *)
let classify input =
  let at off : Source.pos = { src = source input; off } in
  match scan_brackets input with
  | _, Some off ->
    let c = Cp.str (Cp.array input).(off) in
    Invalid (syntax_error ~pos:(at off) "E0809" (Printf.sprintf "this `%s` closes no bracket" c))
  | Some off, None ->
    Invalid (syntax_error ~pos:(at off) "E0808" "the input ends before this bracket, string or `\\(` is closed")
  | None, None -> (
    match parse ~exprs:true (source (with_comma input)) with
    | [] -> Empty
    | [ IExpr _ ] -> Expr
    | items -> (
      let names = function
        | IValue (n, _, _, _) | IAnn (n, _, _, _, _) | IImpl (n, _, _, _) | IAlias (n, _, _, _, _) | INs (n, _, _)
        | INsAlias (n, _, _, _) -> [ n ]
        | IType d -> d.tname :: List.map (fun c -> c.cn) d.ctors
        | IEffect d -> d.ename :: List.map (fun (n, _, _) -> n) d.ops
        | IDestr _ | IExpr _ | IProject _ -> []
      in
      match List.find_opt (function IExpr _ | IProject _ -> true | _ -> false) items with
      | Some it ->
        Invalid
          (syntax_error ~pos:(item_pos it) "E0806"
             "an input is either one expression or a sequence of definitions (`project { }` and expressions among \
              definitions are not accepted)")
      | None -> Defs (List.sort_uniq compare (List.concat_map names items)))
    | exception Diag.Error e ->
      (* a position in the `,` added after the input is the end of the input *)
      let cps = Cp.array input in
      let rec last k = if k > 0 && Lexer.is_space cps.(k - 1) then last (k - 1) else k in
      let n = last (Array.length cps) in
      Invalid
        { e with pos = Option.map (fun (q : Source.pos) -> if q.off >= n then at n else q) e.pos; warnings = [] })

let help = ";; expr: evaluate and print (run it if Io) / name: expr: define / :type expr / :defs / :reset / :quit"

(* once: rana -e, where Io.exit and a Fail left at the entry end the process *)
type session = { once : bool; mutable defs : (string list * string) list; shown : (string, unit) Hashtbl.t }

let session ~once = { once; defs = []; shown = Hashtbl.create 8 }
let outln s = !Rt.out (s ^ "\n")
let errln s = !Rt.err (s ^ "\n")

(* the program for an input, and the parts that the user wrote (offset and text, the newest first) *)
type program = { text : string; segments : (int * string) list }

let program s body =
  let b = Buffer.create 256 and len = ref 0 and segments = ref [] in
  let add t = Buffer.add_string b t; len := !len + Cp.length t in
  let user t = segments := (!len, t) :: !segments; add t in
  List.iter (fun (_, d) -> user d; add "\n") s.defs;
  let entry e = add (entry_name ^ ": (\n"); user (without_comma e); add "\n),\n" in
  (match body with
   | `Defs -> ()
   | `Type e -> entry e
   | `Run e -> add (Printf.sprintf "project { entry: Main.%s, },\n" entry_name); entry e);
  { text = Buffer.contents b; segments = !segments }

(* a position in the program as one in the input the user wrote; text added around the input is the start of the newest
   input *)
let remap p (q : Source.pos) : Source.pos option =
  if q.src.name <> "<repl>" then Some q
  else
    match (List.find_opt (fun (start, t) -> q.off >= start && q.off <= start + Cp.length t) p.segments, p.segments) with
    | Some (start, t), _ -> Some { src = source t; off = q.off - start }
    | None, (_, t) :: _ ->
      let cps = Cp.array t in
      let rec first k = if k < Array.length cps && Lexer.is_space cps.(k) then first (k + 1) else k in
      Some { src = source t; off = first 0 }
    | None, [] -> None

(* each warning is shown once *)
let warn s p =
  List.iter (fun (w : Diag.warn) ->
      let r = Diag.render Warning w.wcode w.wmsg (remap p w.wpos) [] in
      if not (Hashtbl.mem s.shown r) then (Hashtbl.add s.shown r (); errln r))

(* f on the loaded program; an error is its text and the exit code of rana -e *)
let run s mode p f =
  try
    let l = Driver.load [ ("<repl>", p.text) ] "." mode in
    let r = f l in
    warn s p l.warnings;
    Ok r
  with
  | Rt.Entry_failed msg when not s.once -> Error ("failed: " ^ msg, 1)
  | Diag.Error e ->
    warn s p e.warnings;
    let related = List.filter_map (fun (q, n) -> Option.map (fun q -> (q, n)) (remap p q)) e.related in
    Error (Diag.render e.kind e.code e.msg (Option.bind e.pos (remap p)) related, 2)
  | Diag.Runtime (code, msg) -> Error (Diag.render_runtime code msg, 3)

let check s body = run s Driver.Check (program s body)

(* one input; the exit code of rana -e *)
let eval s input =
  let failed (text, code) = errln text; code in
  let invalid (e : Diag.err) = failed (Diag.render e.kind e.code e.msg e.pos [], 2) in
  let line = String.trim input in
  let type_ = ":type " in
  match line with
  | "" -> 0
  | ":quit" | ":q" -> raise Quit
  | ":defs" -> List.iter (fun (_, d) -> outln d) s.defs; 0
  | ":reset" -> s.defs <- []; outln ";; definitions cleared"; 0
  | ":help" -> outln help; 0
  | _ when String.starts_with ~prefix:type_ line -> (
    let k = String.length type_ in
    let e = String.sub line k (String.length line - k) in
    match classify e with
    | Invalid e -> invalid e
    | Defs _ | Empty -> invalid (syntax_error "E0807" "`:type` takes one expression")
    | Expr -> (
      match check s (`Type e) (fun l -> List.assoc ("Main." ^ entry_name) l.report) with
      | Ok t -> outln t; 0
      | Error e -> failed e))
  | _ -> (
    match classify input with
    | Empty -> 0
    | Invalid e -> (
      (* checked with the definitions too, which may explain it as a value read as a type annotation *)
      let hinted =
        if not (List.mem e.code Driver.annotation_codes) then None
        else begin
          let old = s.defs in
          s.defs <- old @ [ ([], with_comma input) ];
          let r = check s `Defs ignore in
          s.defs <- old;
          match r with Error e when !Driver.annotation_hinted -> Some e | _ -> None
        end
      in
      match hinted with Some e -> failed e | None -> invalid e)
    | Defs names -> (
      let old = s.defs in
      s.defs <- List.filter (fun (ns, _) -> not (List.exists (fun n -> List.mem n names) ns)) old @ [ (names, with_comma input) ];
      match check s `Defs ignore with
      | Ok () -> outln (";; " ^ String.concat " " names); 0
      | Error e -> s.defs <- old; failed e)
    | Expr -> (
      match run s Run (program s (`Run input)) Driver.run_entry with
      | Ok (Shown t) -> outln t; 0
      | Ok Ran -> 0
      | Error e -> failed e
      | exception Rt.Exit_code n when not s.once -> outln (Printf.sprintf "[exit %d]" n); 0))

(* rana repl, until :quit or the end of standard input *)
let interactive () =
  let s = session ~once:false in
  outln (Printf.sprintf ";; Rana %s (%s) REPL. :help for help, :quit to exit" Driver.version Driver.language_label);
  let rec go buf =
    !Rt.out (if buf = "" then "rana> " else "....> ");
    match !Rt.read_line () with
    | None -> if buf <> "" then ignore (eval s buf)
    | Some l ->
      let chop c l = if String.ends_with ~suffix:c l then String.sub l 0 (String.length l - 1) else l in
      let l = Cp.decode_lossy (chop "\r" (chop "\n" l)) in
      if buf = "" && String.trim l = "" then go ""
      else
        let text = if buf = "" then l else buf ^ "\n" ^ l in
        if input_open text then go text else (ignore (eval s text); go "")
  in
  try go "" with Quit -> ()

(* rana test -e: the input as a source whose Test bindings can be run. Its expressions are not evaluated: they are
   replaced by spaces, with the warning W0016 *)
let test_source input =
  let src = source (with_comma input ^ "\n") in
  let cps = Array.copy src.cps in
  let rec blank = function
    | (IExpr _ as it) :: rest ->
      let start = (item_pos it).off in
      let stop = match rest with next :: _ -> (item_pos next).off | [] -> Array.length cps in
      for k = start to stop - 1 do if cps.(k) <> 10 then cps.(k) <- 32 done;
      errln
        (Diag.render Warning "W0016"
           "`rana test -e` runs only the `Test` bindings of its input; this expression is not evaluated"
           (Some { src; off = start }) []);
      blank rest
    | _ :: rest -> blank rest
    | [] -> ()
  in
  blank (parse ~exprs:true src);
  Cp.slice cps 0 (Array.length cps)
