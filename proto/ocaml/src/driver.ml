(* The stages: lexing and parsing, desugaring, checking, intermediate code, evaluation. *)
open Source
open Syntax

let version = "0.16.3"
let version_mp = "0.16"
let language_label = "Ranuncula " ^ version_mp ^ " Beta"

let nesting_limit =
  "implementation limit: the expression is nested too deeply to check (split deeply nested parentheses, long `|>` \
   chains or `do` blocks, or `case` with many arms)"

let recursion_limit = Rt.recursion_limit
let sf = Printf.sprintf
let err ?related p code msg = Diag.fail ?related Diag.Syntax code msg (Some p)

type mode = Run | Check | Test | Serve

type loaded = {
  program : Core.program;
  last_id : int;
  ctors : (string * Value.ctor) list;
  warnings : Diag.warn list;
  report : (string * string) list; (* names and types, for `rana check` *)
  tests : (string * string) list;  (* names and slots of the definitions of type Test *)
  lib_files : string list;         (* the files of the folders of `libs` *)
}

(* a file's bytes as text; invalid UTF-8 is the error E0104 at its place *)
let decode name bytes =
  match Cp.check_utf8 bytes with
  | Ok () -> bytes
  | Error i ->
    let src = Source.make name (String.sub bytes 0 i ^ " ") in
    err { src; off = Array.length src.cps - 1 } "E0104"
      (sf "the source is not valid UTF-8 (byte 0x%02X)" (Char.code bytes.[i]))

let old_extension_msg dir files =
  let base = List.map Filename.basename files in
  let one = List.length files = 1 in
  let first = List.hd base in
  sf
    "%s in the folder `%s` %s not read: sources end with `.rana` since Rana 0.15 (rename %s, such as with `git mv %s \
     %s.rana`)"
    (String.concat ", " (List.map (sf "`%s`") base))
    dir
    (if one then "is" else "are")
    (if one then "it" else "them")
    first (Filename.remove_extension first)

(* ---- project { } ---- *)
let check_project entries =
  let seen = Hashtbl.create 4 in
  List.iter
    (fun e ->
      if not (List.mem e.key [ "entry"; "spec"; "libs" ]) then
        err e.kpos "E0614"
          (sf "unknown item `%s` in `project { }` (the items are `entry`, `spec` and `libs`)" e.key);
      if Hashtbl.mem seen e.key then err e.kpos "E0608" (sf "`%s` is written twice in `project { }`" e.key);
      Hashtbl.replace seen e.key ();
      let v = e.value in
      if e.key = "entry" && not (v <> "" && v.[0] >= 'A' && v.[0] <= 'Z' && String.contains v '.' && e.list = None)
      then err e.vpos "E0609" "`entry` is the full name of a definition, such as `Main.main`";
      if e.key = "libs" && e.list = None then
        err e.vpos "E0617" "`libs` is a list of folders, such as `libs: [\"../geo-lib\"]`";
      if e.key = "spec" then begin
        let parts = String.split_on_char '.' v in
        let n = List.length parts in
        if not (e.list = None && (n = 2 || n = 3)
                && List.for_all (fun x -> x <> "" && Lexer.string_forall Numlit.is_dec x) parts)
        then err e.vpos "E0610" "`spec` is a version such as `0.16` or `0.16.1`"
      end)
    entries;
  List.filter_map
    (fun e ->
      let num s = Big.parse s in
      match (String.split_on_char '.' e.value, String.split_on_char '.' version) with
      | a :: b :: _, x :: y :: _ when e.key = "spec" && not (Big.equal (num a) (num x) && Big.equal (num b) (num y)) ->
        Some
          (Diag.warn e.vpos "W0010"
             (sf "the project spec %s differs from the version %s.%s of the running Rana" e.value x y))
      | _ -> None)
    entries

(* ---- the prelude ---- *)
let prelude_items =
  lazy
    (let toks = Lexer.tokenize ~internal:true (Source.make "<prelude>" Prelude_source.text) in
     let types = Parser.Type_names.create () in
     Parser.Type_names.collect types toks;
     Parser.parse_source ~internal:true toks types)

let phases = ref false
let last_phase = ref 0.

(* RANA_PHASES: the time of each phase, on standard error *)
let phase name =
  if !phases then begin
    let t = !Platform.now_ms () in
    if !last_phase > 0. then Printf.eprintf "rana: phase %-16s %7.1f ms\n%!" name (t -. !last_phase);
    last_phase := t
  end

(* a checker that has done the prelude *)
let check_prelude () =
  let ds = Desugar.create () in
  let items = Desugar.lower_prelude ds (Lazy.force prelude_items) in
  ds.warnings <- [];
  phase "parse prelude";
  let c = Base.create ds in
  Checker.check_prelude c items;
  phase "check prelude";
  (ds, c)

(* instead of check_prelude, where the program has a snapshot of its result (experiments/snapshot) *)
let restore_prelude : (unit -> Desugar.t * Base.t) option ref = ref None

let fresh_checker () =
  match !restore_prelude with
  | None -> check_prelude ()
  | Some f -> let r = f () in phase "restore prelude"; r

let internal_names = ref false

(* one source, read on its own (its own types decide how right sides are read) *)
let parse ?(internal = false) ?(exprs = false) src =
  let toks = Lexer.tokenize ~internal src in
  let types = Parser.Type_names.create () in
  Parser.Type_names.collect types toks;
  Parser.parse_source ~internal ~exprs toks types

(* for `rana lsp`: the text of a file of a library that is open in the editor, and the files of the folders of `libs` that
   the last load read (after an error too) *)
let open_text : (string -> string option) ref = ref (fun _ -> None)
let last_lib_files = ref []

let load_once sources base_dir mode =
  last_lib_files := [];
  Extern.base_dir := base_dir;
  Hashtbl.reset Extern.modules;
  Hashtbl.reset Extern.specs;
  let warns = ref [] in
  let toks = List.map (fun (n, t) -> Lexer.tokenize ~internal:!internal_names (Source.make n t)) sources in
  let types = Parser.Type_names.create () in
  List.iter (Parser.Type_names.collect types) toks;
  let parse_all () = List.map (fun t -> Parser.parse_source t types) toks in
  let parsed = parse_all () in
  (* the folders of `libs`: their files are read, and their type names known, before the program is parsed again *)
  let libs =
    List.concat_map
      (function
        | IProject (es, _) ->
          List.concat_map (fun e -> if e.key = "libs" then Option.value ~default:[] e.list else []) es
        | _ -> [])
      (List.concat parsed)
  in
  let seen_lib = Hashtbl.create 4 and lib_files = ref [] in
  let lib_sources =
    List.map
      (fun (path, pos) ->
        let dir = Platform.join base_dir path in
        if not (Platform.is_dir dir) then
          err pos "E0618"
            (sf
               "the library folder `%s` does not exist (paths in `libs` start from the folder of the file with \
                `project { }`)"
               path);
        (* without `real_path` in the WASM versions, `..` is at least resolved in the text *)
        let key = Path_fns.normalize (!Platform.real_path dir) in
        if Hashtbl.mem seen_lib key then err pos "E0619" (sf "the library folder `%s` is written twice in `libs`" path);
        Hashtbl.replace seen_lib key ();
        let old = Platform.old_source_files dir in
        if old <> [] then warns := Diag.warn pos "W0017" (old_extension_msg path old) :: !warns;
        let read f =
          match !open_text f with
          | Some t -> Lexer.tokenize (Source.make f t)
          | None -> (
            match Platform.read_bytes f with
            | b -> Lexer.tokenize (Source.make f (decode f b))
            | exception Sys_error m -> err pos "E0803" ("cannot read the file: " ^ m))
        in
        let files = Platform.source_files dir in
        lib_files := !lib_files @ files;
        (path, List.map read files))
      libs
  in
  last_lib_files := !lib_files;
  List.iter (fun (_, ts) -> List.iter (Parser.Type_names.collect types) ts) lib_sources;
  let parsed = if lib_sources <> [] then parse_all () else parsed in
  let lib_nss =
    List.concat_map
      (fun (path, ts) ->
        List.concat_map
          (fun t ->
            List.map
              (function
                | INs (name, p, items) -> (name, p, items, path)
                | INsAlias (name, p, target, _) ->
                  err p "E0623"
                    (sf
                       "the alias `%s: %s,` directly in a file of the library `%s` would be a binding of `Main`; write \
                        it inside a namespace of the library, such as `Lib: { %s: %s, },`"
                       name target path name target)
                | it ->
                  err (item_pos it) "E0620"
                    (sf
                       "a file of the library `%s` can only have namespace bindings `Name: { },` directly inside it \
                        (no `project { }` and no bindings of `Main`)"
                       path))
              (Parser.parse_source t types))
          ts)
      lib_sources
  in
  let projects = ref [] and nss = ref [] and loose_main = ref None in
  List.iter2
    (fun (fname, _) items ->
      let loose =
        List.filter
          (function
            | IProject (es, p) -> projects := (es, p) :: !projects; false
            | INs (n, p, its) -> nss := (n, p, its) :: !nss; false
            | _ -> true)
          items
      in
      if loose <> [] then begin
        let p = item_pos (List.hd loose) in
        (match !loose_main with
        | Some (other, _, op) ->
          err p "E0615"
            ~related:[ (op, "the bindings outside a namespace of the other file begin here") ]
            (sf
               "bindings outside a namespace are written in two files, `%s` and `%s` (only one file of a program can \
                have them; wrap the bindings of the other file in `Name: { },`)"
               other fname)
        | None -> ());
        nss := ("Main", { p with off = 0 }, loose) :: !nss;
        loose_main := Some (fname, loose, p)
      end)
    sources parsed;
  let nss = List.rev !nss in
  (* a namespace of a library is at the top level; one bound twice is an error *)
  let lib_seen = Hashtbl.create 8 in
  List.iter (fun (n, _, _) -> Hashtbl.replace lib_seen n None) nss;
  List.iter
    (fun (n, p, _, path) ->
      match Hashtbl.find_opt lib_seen n with
      | Some None -> err p "E0621" (sf "the namespace `%s` of the library `%s` is also bound by the program" n path)
      | Some (Some other) when other <> path ->
        err p "E0622" (sf "the namespace `%s` is bound by two libraries, `%s` and `%s`" n other path)
      | _ -> Hashtbl.replace lib_seen n (Some path))
    lib_nss;
  let all = nss @ List.map (fun (n, p, items, _) -> (n, p, items)) lib_nss in
  (match !loose_main with
  | Some (file, loose, lp) ->
    List.iter
      (fun (n, p, items) ->
        if n = "Main" && items != loose then
          err p "E0616"
            ~related:[ (lp, "the bindings outside a namespace begin here") ]
            (sf
               "`Main: { }` binds the namespace `Main`, which already holds the bindings outside a namespace in `%s` \
                (move those bindings into `Main: { }`, or use another name)"
               file))
      all
  | None -> ());
  let seen_ns = Hashtbl.create 8 in
  List.iter
    (fun (n, p, _) ->
      match Hashtbl.find_opt seen_ns n with
      | Some q when q.src == p.src ->
        err p "E0613"
          (sf "the namespace `%s` is written twice in this file (bindings outside a namespace are the namespace `Main`)" n)
      | Some _ ->
        err p "E0611" (sf "the namespace `%s` is written in two files (write each namespace `Name: { }` in one file)" n)
      | None -> Hashtbl.replace seen_ns n p)
    all;
  let project =
    match List.rev !projects with
    | [] -> []
    | [ (es, _) ] -> es
    | _ :: (_, p) :: _ -> err p "E0602" "there are two `project { }`s (a program has at most one)"
  in
  let warns = List.rev !warns @ check_project project in
  let entry =
    Option.map (fun e -> (e.value, e.vpos)) (List.find_opt (fun (e : proj_entry) -> e.key = "entry") project)
  in
  phase "parse program";
  let ds, c = fresh_checker () in
  let warnings () = warns @ List.rev ds.warnings in
  let program =
    try
      let xns = Desugar.lower_program ds all in
      Checker.check_after_prelude c xns entry (mode = Run || mode = Serve)
    with Diag.Error e as ex ->
      e.warnings <- warnings () @ e.warnings;
      raise ex
  in
  let warnings = warnings () @ Checker.warnings c in
  let fail p code msg =
    try Diag.fail Diag.Type code msg (Some p) with Diag.Error e as ex -> e.warnings <- warnings; raise ex
  in
  (match entry with
  | Some (name, p) when mode = Run && program.server ->
    fail p "E0573"
      (sf
         "the entry `%s` is the handler of a server (`Request -> Eff {..} Response`); start it with `rana serve`, or \
          make a Worker with `rana bundle --target workers`"
         name)
  | Some (name, p) when mode = Serve && not program.server ->
    fail p "E0574"
      (sf
         "the entry `%s` is not the handler of a server; a server's entry has the type `Request -> Eff {..} Response`"
         name)
  | _ -> ());
  phase "check program";
  { program; last_id = c.id_counter; ctors = Hashtbl.fold (fun k v l -> (k, v) :: l) c.ctor_infos [];
    warnings; report = List.rev c.report; tests = List.rev c.tests;
    lib_files = !lib_files }

(* the errors that a right side read as a type annotation by mistake can cause *)
let annotation_codes = [ "E0296"; "E0451"; "E0407"; "E0262"; "E0408"; "E0409" ]

(* if the binding `name: Type ...` at or before p checks with its right side in parentheses, a note saying so *)
let annotation_hint sources base_dir (p : pos) =
  match List.assoc_opt p.src.name sources with
  | None -> None
  | Some text -> (
    let src = Source.make p.src.name text in
    let toks = Lexer.tokenize src in
    let n = Array.length toks in
    let tok i = if i < n then toks.(i).Lexer.tok else Lexer.Eof in
    let item_start i = i = 0 || match tok (i - 1) with Lexer.Comma | Sym "{" -> true | _ -> false in
    let lower v = v <> "" && not (v.[0] >= 'A' && v.[0] <= 'Z') in
    let upper v = v <> "" && v.[0] >= 'A' && v.[0] <= 'Z' && not (String.contains v '.') in
    let best = ref (-1) in
    Array.iteri
      (fun i (t : Lexer.token) ->
        if t.pos.off <= p.off then
          match (tok i, tok (i + 1), tok (i + 2)) with
          | Name v, Sym ":", Name h when item_start i && lower v && upper h -> best := i
          | _ -> ())
      toks;
    let rec stop j depth =
      if j >= n then -1
      else
        match tok j with
        | Sym o when List.mem o Text_fns.openers -> stop (j + 1) (depth + 1)
        | Sym (")" | "]" | "}") -> if depth = 0 then -1 else stop (j + 1) (depth - 1)
        | Kw "where" when depth = 0 -> -1
        | (Comma | Kw "deprecated") when depth = 0 -> j
        | Eof -> -1
        | _ -> stop (j + 1) depth
    in
    let j = if !best < 0 then -1 else stop (!best + 2) 0 in
    if j < 0 || p.off > toks.(j).pos.off then None
    else
      let a = toks.(!best + 2).pos.off and z = toks.(j).pos.off in
      let rhs = Source.slice src a z in
      let fixed = Source.slice src 0 a ^ "(" ^ rhs ^ ")" ^ Source.slice src z (Array.length src.cps) in
      let sources = List.map (fun (n, t) -> (n, if n = p.src.name then fixed else t)) sources in
      (* the names of this check would be those of another text *)
      let recording = !Base.Record.on and libs = !last_lib_files in
      Base.Record.on := false;
      let checked () =
        Fun.protect ~finally:(fun () -> Base.Record.on := recording; last_lib_files := libs)
          (fun () -> load_once sources base_dir Check)
      in
      match checked () with
      | exception (Diag.Error _ | Diag.Runtime _ | Stack_overflow) -> None
      | _ ->
        let name = match tok !best with Name v -> v | _ -> "" in
        let one_line = String.concat " " (Text_fns.words rhs) in
        let cps = Cp.array one_line in
        let rhs = if Array.length cps > 40 then Cp.slice cps 0 37 ^ "..." else one_line in
        Some
          ( toks.(!best).pos,
            sf
              "`%s: %s` is read as a type annotation, because its right side starts with a type name; if it is meant \
               as a value, wrap the right side in parentheses: `%s: (%s)`"
              name rhs name rhs ))

(* whether the last error of load has this note *)
let annotation_hinted = ref false

let load sources base_dir mode =
  annotation_hinted := false;
  match load_once sources base_dir mode with
  | l -> l
  (* an expression nested too deeply exhausts the host stack in the parser, desugaring or the checker *)
  | exception Stack_overflow -> Diag.fail Diag.Syntax "E0601" nesting_limit None
  | exception (Diag.Error ({ pos = Some p; _ } as e) as ex) when List.mem e.code annotation_codes -> (
    match annotation_hint sources base_dir p with
    | Some h -> annotation_hinted := true; raise (Diag.Error { e with related = e.related @ [ h ] })
    | None | (exception Diag.Error _) -> raise ex)

(* ---- running ---- *)

(* the thunks of the program's globals; the state of Rt is set for it *)
let session l =
  Rt.set_ctors l.ctors;
  let g = Compile.run l.program l.last_id in
  phase "session";
  Machine.set_globals g;
  Hashtbl.find g

(* the handler of a program loaded with the mode Serve *)
let entry l = match l.program.entry with Some (key, _) -> session l key | None -> Diag.internal "no entry"

type outcome = Shown of string | Ran (* an Eff entry: its output has been written *)

let run_entry l =
  let global = session l in
  match l.program.entry with
  | None -> Diag.fail Diag.Type "E0459" "no entry" None
  | Some (key, _) -> (
    try
      match l.program.inspect with
      | Some slot -> Shown (Eval.display (Eval.force (global slot)))
      | None -> ignore (Eval.run_eff (global key) Io_base); Ran
    with
    | Stack_overflow -> Diag.runtime_code "R0016" recursion_limit
    | Out_of_memory -> Rt.out_of_memory ())

type test_result = { tname : string; passed : bool; reason : string; crashed : bool }

let run_tests l =
  let global = session l in
  List.map
    (fun (tname, slot) ->
      let failed ?(crashed = false) reason = { tname; passed = false; reason; crashed } in
      match Eval.force (global slot) with
      | Con ({ tag = 0; _ }, _) -> { tname; passed = true; reason = ""; crashed = false }
      | Con (_, [| x |]) -> (
        match Eval.force x with Text s -> failed (Diag.escape s) | _ -> failed "")
      | _ -> failed ""
      | exception Diag.Runtime (code, msg) -> failed ~crashed:true (Diag.render_runtime code msg)
      | exception (Stack_overflow | Eval.Too_deep | Eval.Need _ | Eval.Need_call _) -> failed ~crashed:true (Diag.render_runtime "R0016" recursion_limit)
      | exception Out_of_memory -> failed ~crashed:true (Diag.render_runtime "R0001" "out of memory"))
    l.tests

(* the lines `ok   name` / `FAIL name: reason` and the summary *)
let format_tests rs =
  let line r =
    if r.passed then "ok   " ^ r.tname else "FAIL " ^ r.tname ^ if r.reason = "" then "" else ": " ^ r.reason
  in
  let passed = List.length (List.filter (fun r -> r.passed) rs) in
  String.concat "\n" (List.map line rs @ [ sf ";; tests: %d, passed: %d" (List.length rs) passed ])

let format_report l = String.concat "\n" (List.map (fun (n, d) -> n ^ ": " ^ d) l.report)
