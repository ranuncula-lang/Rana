(* `rana lsp`: a Language Server Protocol server over standard input and output. A port of rana.Lsp of the Scala
   implementation.

   Features: diagnostics, hover (type and `;;;` docs), go to definition, completion, formatting (as `rana fmt`), and a
   quickfix for E0119.
   - If the folder of the opened file holds two or more sources that `rana FOLDER` reads and the file is one of them,
     every source of the folder is checked as one program; otherwise the file alone.
   - Open documents use their unsaved content.
   - A changed document is checked when no input arrives for `--delay` seconds, or when a request needs the result.
   Positions are UTF-8 code units if the client offers utf-8 in positionEncodings, otherwise UTF-16 code units. *)
open Json
module Record = Base.Record

exception Quit of int

let sf = Printf.sprintf

(* ---- receiving and sending (Content-Length framing) ---- *)
(* what has been read and not handled is from `start` to `stop`; there is no end of headers before `scanned` *)
let buf = ref (Bytes.create 65536)
let start = ref 0
let stop = ref 0
let scanned = ref 0
let at_end = ref false

(* read what there is, waiting for it if there is nothing *)
let fill () =
  if Bytes.length !buf - !stop < 65536 then begin
    let live = !stop - !start in
    let b = if live + 65536 > Bytes.length !buf / 2 then Bytes.create (2 * (live + 65536)) else !buf in
    Bytes.blit !buf !start b 0 live;
    buf := b;
    scanned := !scanned - !start;
    start := 0;
    stop := live
  end;
  (* asked for as much as the channel's own buffer holds, it keeps nothing back, which Platform.wait_input would not see *)
  match In_channel.input stdin !buf !stop (Bytes.length !buf - !stop) with
  | 0 | (exception Sys_error _) -> at_end := true
  | n -> stop := !stop + n

type message = Body of string | Bad_header

let take_message () =
  let b = !buf in
  let rec headers_end i =
    if i + 3 >= !stop then None
    else if Bytes.get b i = '\r' && Bytes.get b (i + 1) = '\n' && Bytes.get b (i + 2) = '\r' && Bytes.get b (i + 3) = '\n'
    then Some i
    else headers_end (i + 1)
  in
  match headers_end (max !start !scanned) with
  | None -> scanned := max !start (!stop - 3); None
  | Some h -> (
    scanned := h;
    let content_length l =
      match String.index_opt l ':' with
      | Some k when String.lowercase_ascii (String.trim (String.sub l 0 k)) = "content-length" ->
        let v = String.trim (String.sub l (k + 1) (String.length l - k - 1)) in
        Some (if v <> "" && String.for_all (fun c -> c >= '0' && c <= '9') v then int_of_string_opt v else None)
      | _ -> None
    in
    match List.find_map content_length (String.split_on_char '\n' (Bytes.sub_string b !start (h - !start))) with
    | None | Some None -> start := h + 4; scanned := !start; Some Bad_header
    | Some (Some n) ->
      if !stop - (h + 4) < n then None
      else begin
        start := h + 4 + n;
        scanned := !start;
        Some (Body (Cp.decode_lossy (Bytes.sub_string b (h + 4) n)))
      end)

(* the function that writes to standard output *)
let output = ref ignore

let send fields =
  let body = to_string (Obj (("jsonrpc", Str "2.0") :: fields)) in
  !output (sf "Content-Length: %d\r\n\r\n%s" (String.length body) body)

let respond id result = send [ ("id", id); ("result", result) ]
let respond_error id code msg = send [ ("id", id); ("error", Obj [ ("code", Int code); ("message", Str msg) ]) ]
let notify meth params = send [ ("method", Str meth); ("params", params) ]

(* ---- URIs and paths ---- *)
let path_of_uri uri =
  let s = if String.starts_with ~prefix:"file://" uri then String.sub uri 7 (String.length uri - 7) else uri in
  let n = String.length s in
  let b = Buffer.create n in
  let hex c = match c with '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false in
  let rec go i =
    if i < n then
      if s.[i] = '%' && i + 2 < n && hex s.[i + 1] && hex s.[i + 2] then begin
        Buffer.add_char b (Char.chr (int_of_string ("0x" ^ String.sub s (i + 1) 2)));
        go (i + 3)
      end
      else begin Buffer.add_char b s.[i]; go (i + 1) end
  in
  go 0;
  Cp.decode_lossy (Buffer.contents b)

let uri_of_path p =
  let b = Buffer.create 80 in
  Buffer.add_string b "file://";
  String.iter
    (function
      | ('A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '/' | '-' | '_' | '.' | '~') as c -> Buffer.add_char b c
      | c -> Printf.bprintf b "%%%02X" (Char.code c))
    p;
  Buffer.contents b

(* absolute, without `.` and `..` *)
let absolute p = Path_fns.normalize (if Filename.is_relative p then Sys.getcwd () ^ "/" ^ p else p)

(* ---- positions: offsets in code points, and lines with columns in the encoding agreed on ---- *)
let utf8 = ref false

let width c =
  if !utf8 then if c < 0x80 then 1 else if c < 0x800 then 2 else if c < 0x10000 then 3 else 4
  else if c >= 0x10000 then 2
  else 1

let position cps off =
  let off = max 0 (min off (Array.length cps)) in
  let line = ref 0 and col = ref 0 in
  for i = 0 to off - 1 do
    if cps.(i) = 10 then begin incr line; col := 0 end else col := !col + width cps.(i)
  done;
  Obj [ ("line", Int !line); ("character", Int !col) ]

let offset cps line character =
  let n = Array.length cps in
  let rec go i line col =
    if i >= n then n
    else if line > 0 then go (i + 1) (if cps.(i) = 10 then line - 1 else line) col
    else if col <= 0 || cps.(i) = 10 then i
    else go (i + 1) line (col - width cps.(i))
  in
  go 0 line character

(* the name (a run of characters that are not delimiters) around an offset *)
let token_at cps off =
  let n = Array.length cps in
  let off = min off n in
  let rec first a = if a > 0 && not (Lexer.is_delim cps.(a - 1)) then first (a - 1) else a in
  let rec last b = if b < n && not (Lexer.is_delim cps.(b)) then last (b + 1) else b in
  let a = first off and b = last off in
  if a = b then None else Some (a, b)

let range cps a b = Obj [ ("start", position cps a); ("end", position cps b) ]

let token_range cps off =
  range cps off (match token_at cps off with Some (_, e) when e > off -> e | _ -> min (Array.length cps) (off + 1))

(* ---- documents and the results of checks ---- *)
type place = { path : string; off : int }
type target = Local of place | Global of string | Prelude

type checked = {
  refs : (place * string * target * Types.ty) list;  (* the latest first, as are the locals *)
  locals : (place * string * Types.ty) list;
  defs : (string * place) list;                      (* full names, in written order *)
  report : (string * string) list;                   (* full names and types *)
}

let docs : (string, string) Hashtbl.t = Hashtbl.create 8
let dirty : (string, unit) Hashtbl.t = Hashtbl.create 8
let units : (string, checked) Hashtbl.t = Hashtbl.create 8       (* by each of the files *)
let published : (string, string list) Hashtbl.t = Hashtbl.create 8

let read_text path =
  match Hashtbl.find_opt docs path with
  | Some t -> t
  | None -> ( try Cp.decode_lossy (Platform.read_bytes path) with Sys_error _ -> "")

let cps_of path = Cp.array (read_text path)

(* the names and paths of the sources checked with a file *)
let sources_with path =
  let files = Platform.source_files (Platform.dir_of path) in
  if List.length files >= 2 && List.exists (fun f -> absolute f = path) files then
    List.map (fun f -> (Filename.basename f, absolute f)) files
  else [ (Filename.basename path, path) ]

let diagnostic cps kind code msg off =
  [ ("range", token_range cps off); ("severity", Int (if kind = Diag.Warning then 2 else 1)); ("code", Str code);
    ("source", Str "rana"); ("message", Str (Diag.kind_text kind ^ ": " ^ Diag.escape msg)) ]

let publish path ds =
  notify "textDocument/publishDiagnostics" (Obj [ ("uri", Str (uri_of_path path)); ("diagnostics", Arr ds) ])

let check path =
  let t0 = !Platform.now_ms () in
  let sources = List.map (fun (n, p) -> (n, p, read_text p)) (sources_with path) in
  Driver.open_text := (fun f -> Hashtbl.find_opt docs (absolute f));
  Record.clear ();
  Record.on := true;
  let error ?pos kind code msg = Error { Diag.kind; code; msg; pos; related = []; warnings = [] } in
  let outcome =
    Fun.protect ~finally:(fun () -> Record.on := false)
      (fun () ->
        match Driver.load (List.map (fun (n, _, t) -> (n, t)) sources) (Platform.dir_of path) Check with
        | l -> Ok l
        | exception Diag.Error e -> Error e
        | exception Diag.Runtime (code, msg) -> error Run code msg
        | exception Out_of_memory -> error Run "R0001" "out of memory")
  in
  (* the files of the folders of `libs` belong to the program: their diagnostics and names are reported too *)
  let files =
    sources
    @ List.filter_map
        (fun n ->
          let p = absolute n in
          if List.exists (fun (_, q, _) -> q = p) sources then None else Some (n, p, read_text p))
        !Driver.last_lib_files
  in
  let place (pos : Source.pos) =
    List.find_map (fun (n, p, _) -> if n = pos.src.name then Some { path = p; off = pos.off } else None) files
  in
  let diags = ref [] in
  let add p kind code msg off more = diags := (p, Obj (diagnostic (cps_of p) kind code msg off @ more)) :: !diags in
  List.iter
    (fun (w : Diag.warn) ->
      Option.iter (fun at -> add at.path Warning w.wcode w.wmsg at.off []) (place w.wpos))
    (match outcome with Ok l -> l.warnings | Error e -> e.warnings);
  (match outcome with
   | Ok _ -> ()
   | Error e -> (
     match Option.bind e.pos place with
     | None -> add path e.kind e.code e.msg 0 []
     | Some at ->
       let related (q, note) =
         Option.map
           (fun at ->
             Obj
               [ ("location", Obj [ ("uri", Str (uri_of_path at.path)); ("range", token_range (cps_of at.path) at.off) ]);
                 ("message", Str (Diag.escape note)) ])
           (place q)
       in
       add at.path e.kind e.code e.msg at.off
         (if e.related = [] then [] else [ ("relatedInformation", Arr (List.filter_map related e.related)) ])));
  (* after a syntax error there are no names; the previous ones are kept *)
  if !Record.defs <> [] || !Record.refs <> [] then begin
    let report = match !Record.checker with Some c -> List.rev c.report | None -> [] in
    let report =
      match (outcome, Hashtbl.find_opt units path) with
      (* there are types only for what was checked before the error; the others keep their previous ones *)
      | Error _, Some old ->
        let now = Hashtbl.create 64 in
        List.iter (fun (n, _) -> Hashtbl.replace now n ()) report;
        report @ List.filter (fun (n, _) -> not (Hashtbl.mem now n)) old.report
      | _ -> report
    in
    let refs =
      List.filter_map
        (fun (pos, n, (target : Base.target), t) ->
          let target =
            match target with
            | To_local p -> Option.map (fun p -> Local p) (place p)
            | To_global f -> Some (Global f)
            | To_prelude -> Some Prelude
          in
          match (place pos, target) with Some p, Some g -> Some (p, n, g, t) | _ -> None)
        !Record.refs
    in
    let locals = List.filter_map (fun (pos, n, t) -> Option.map (fun p -> (p, n, t)) (place pos)) !Record.locals in
    let defs = List.rev (List.filter_map (fun (n, pos) -> Option.map (fun p -> (n, p)) (place pos)) !Record.defs) in
    List.iter (fun (_, p, _) -> Hashtbl.replace units p { refs; locals; defs; report }) files
  end;
  Record.clear ();
  (* to every file of the program, also without diagnostics; files no longer in it are cleared *)
  let targets = List.map (fun (_, p, _) -> p) files in
  List.iter
    (fun p -> if not (List.mem p targets) then publish p [])
    (Option.value (Hashtbl.find_opt published path) ~default:[]);
  Hashtbl.replace published path targets;
  List.iter
    (fun p -> publish p (List.rev (List.filter_map (fun (q, d) -> if p = q then Some d else None) !diags)))
    targets;
  if Sys.getenv_opt "RANA_LSP_LOG" <> None then
    Printf.eprintf "rana lsp: checked %s in %.0f ms\n%!" path (!Platform.now_ms () -. t0)

let check_dirty () =
  let ps = Hashtbl.fold (fun p () l -> p :: l) dirty [] in
  Hashtbl.reset dirty;
  List.iter check (List.sort String.compare ps)

(* ---- the names of the initial environment: types and docs ---- *)
let prelude =
  lazy
    (let _, c = Driver.fresh_checker () in
     let prim = List.map (fun (n, sg, _, _) -> (n, sg)) Prim_sigs.list in
     let docs = Hashtbl.create 512 in
     let src = Source.make "prelude.rana" Prelude_source.text in
     List.iter
       (fun (d : Doc.def) -> if not (Hashtbl.mem docs d.name) then Hashtbl.replace docs d.name (Doc.doc_above src.cps d.off))
       (Doc.definitions [] (Driver.parse ~internal:true src));
     let typ n =
       match Checker.prelude_type c n with
       | Some t -> Some t
       | None -> Option.map (fun sg -> Types.show (Base.prim_type c n sg)) (List.assoc_opt n prim)
     in
     let names = Hashtbl.fold (fun n _ l -> n :: l) c.globals (List.map fst prim) in
     List.sort_uniq String.compare names
     |> List.filter_map (fun n ->
            if n = "" || n.[0] = '#' || n.[0] = '_' then None
            else Some (n, (typ n, Option.value (Hashtbl.find_opt docs n) ~default:[]))))

(* the name shown for a binding inside an expression; for one made by a sugar (starting with #) the token there *)
let local_name at n =
  if n = "" || n.[0] <> '#' then Some n
  else
    let cps = cps_of at.path in
    match token_at cps at.off with
    | Some (a, b) when a = at.off && cps.(a) <> Char.code '#' && cps.(a) <> Char.code '%' -> Some (Cp.slice cps a b)
    | _ -> None

(* ---- hover and definition ---- *)
type found = F_local of string * place * Types.ty | F_global of string | F_prelude of string

(* a name made by a sugar; #root.x and #prelude.x restate a written name *)
let generated n =
  let longer p = String.length n > String.length p && String.starts_with ~prefix:p n in
  n <> "" && n.[0] = '#' && not (longer "#root." || longer "#prelude.")

(* what the token at an offset refers to: a reference whose written name is the token, or a binding inside an expression
   there, or a definition there, or a reference that a sugar did not make *)
let lookup path off =
  let cps = cps_of path in
  match (Hashtbl.find_opt units path, token_at cps off) with
  | Some u, Some (a, b) ->
    let token = Cp.slice cps a b in
    let at = { path; off = a } in
    let of_ref (_, n, target, t) =
      match target with Local p -> F_local (n, p, t) | Global full -> F_global full | Prelude -> F_prelude n
    in
    let here = List.filter (fun (p, _, _, _) -> p = at) u.refs in
    let first l = List.find_map (fun f -> f ()) l in
    Option.map (fun f -> (u, f))
      (first
         [ (fun () -> Option.map of_ref (List.find_opt (fun (_, n, _, _) -> n = token) here));
           (fun () ->
             List.find_map
               (fun (p, n, t) -> if p = at && local_name p n = Some token then Some (F_local (n, p, t)) else None)
               u.locals);
           (fun () -> List.find_map (fun (full, p) -> if p = at then Some (F_global full) else None) u.defs);
           (fun () -> Option.map of_ref (List.find_opt (fun (_, n, _, _) -> not (generated n)) here)) ])
  | _ -> None

let hover path off =
  match lookup path off with
  | None -> Null
  | Some (u, f) ->
    let signature, docs =
      match f with
      | F_local (n, p, t) -> ([ Option.value (local_name p n) ~default:n ^ ": " ^ Types.show t ], [])
      | F_global full ->
        let types = List.filter_map (fun (n, t) -> if n = full then Some (full ^ ": " ^ t) else None) u.report in
        ( (if types = [] then [ full ] else types),
          match List.assoc_opt full u.defs with Some p -> Doc.doc_above (cps_of p.path) p.off | None -> [] )
      | F_prelude n ->
        let t, docs = Option.value (List.assoc_opt n (Lazy.force prelude)) ~default:(None, []) in
        ([ (match t with Some t -> n ^ ": " ^ t | None -> n) ], docs)
    in
    let value =
      "```rana\n" ^ String.concat "\n" signature ^ "\n```" ^ if docs = [] then "" else "\n\n" ^ String.concat "\n" docs
    in
    Obj [ ("contents", Obj [ ("kind", Str "markdown"); ("value", Str value) ]) ]

let definition path off =
  let location p = Obj [ ("uri", Str (uri_of_path p.path)); ("range", token_range (cps_of p.path) p.off) ] in
  match lookup path off with
  | Some (_, F_local (_, p, _)) -> location p
  | Some (u, F_global full) -> ( match List.assoc_opt full u.defs with Some p -> location p | None -> Null)
  | _ -> Null

(* ---- completion ---- *)

(* the namespace aliases `Alias: Full.Name,` in a text that may have errors *)
let aliases text =
  let word w =
    w <> "" && w.[0] >= 'A' && w.[0] <= 'Z'
    && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '?' | '!' -> true | _ -> false) w
  in
  let pair piece =
    match String.index_opt piece ':' with
    | None -> None
    | Some k ->
      let a = String.trim (String.sub piece 0 k) in
      let t = String.trim (String.sub piece (k + 1) (String.length piece - k - 1)) in
      if word a && List.for_all word (String.split_on_char '.' t) then Some (a, t) else None
  in
  let code l = match String.index_opt l ';' with Some k -> String.sub l 0 k | None -> l in
  List.concat_map
    (fun l ->
      String.map (function '{' | '}' | '\t' | '\r' -> ',' | c -> c) (code l)
      |> String.split_on_char ',' |> List.filter_map pair)
    (String.split_on_char '\n' text)

(* the kinds of the protocol *)
let kind_variable = 6
let kind_module = 9

let completion path off0 =
  let text = read_text path in
  let cps = Cp.array text in
  let off = min off0 (Array.length cps) in
  let rec first a = if a > 0 && not (Lexer.is_delim cps.(a - 1)) then first (a - 1) else a in
  let a = first off in
  let prefix = Cp.slice cps a off in
  let edit_range = range cps a off in
  let seen = Hashtbl.create 256 and items = ref [] in
  let add ?detail label kind =
    if not (Hashtbl.mem seen label) then begin
      Hashtbl.replace seen label ();
      items :=
        Obj
          ([ ("label", Str label); ("kind", Int kind);
             ("textEdit", Obj [ ("range", edit_range); ("newText", Str label) ]) ]
           @ match detail with Some d -> [ ("detail", Str d) ] | None -> [])
        :: !items
    end
  in
  let u = Hashtbl.find_opt units path in
  let types = Hashtbl.create 64 in
  Option.iter
    (fun u -> List.iter (fun (n, t) -> if not (Hashtbl.mem types n) then Hashtbl.replace types n t) u.report)
    u;
  let typ full = Hashtbl.find_opt types full in
  let defs = match u with Some u -> List.filter (fun (n, _) -> n <> "" && n.[0] <> '#') u.defs | None -> [] in
  (* the last definition before the cursor in the file: its namespace is the current one *)
  let enclosing =
    List.fold_left
      (fun acc (n, p) ->
        if p.path <> path || p.off > off0 then acc
        else match acc with Some (_, o) when o > p.off -> acc | _ -> Some (n, p.off))
      None defs
  in
  let segments = String.split_on_char '.' in
  let init l = List.filteri (fun i _ -> i < List.length l - 1) l in
  let last l = List.nth l (List.length l - 1) in
  let current = match enclosing with Some (n, _) -> init (segments n) | None -> [] in
  let initial =
    List.filter (fun (n, _) -> let l = last (segments n) in l = "" || l.[0] <> '_') (Lazy.force prelude)
  in
  (match String.rindex_opt prefix '.' with
   | Some k ->
     (* names inside namespaces: full, or as seen from the current namespace *)
     let q = String.sub prefix 0 (k + 1) in
     let inside q s = String.length s > String.length q && String.starts_with ~prefix:q s in
     List.iter (fun (n, (t, _)) -> if inside q n then add ?detail:t n kind_variable) initial;
     let head = List.hd (segments q) in
     List.iter
       (fun (alias, target) ->
         if alias = head then begin
           let drop p s = String.sub s (String.length p) (String.length s - String.length p) in
           let full = target ^ drop alias q in
           let offer n t = if inside full n then add ?detail:t (alias ^ drop target n) kind_variable in
           List.iter (fun (n, (t, _)) -> offer n t) initial;
           List.iter (fun (n, _) -> offer n (typ n)) defs
         end)
       (aliases text);
     let rec suffixes = function [] -> [] | _ :: r as l -> String.concat "." l :: suffixes r in
     List.iter
       (fun (full, _) ->
         List.iter (fun s -> if inside q s then add ?detail:(typ full) s kind_variable) (suffixes (segments full)))
       defs
   | None ->
     let from = match enclosing with Some (_, o) -> o | None -> 0 in
     Option.iter
       (fun u ->
         List.iter
           (fun (p, n, t) ->
             if p.path = path && p.off >= from && p.off < off0 then
               Option.iter (fun n -> add ~detail:(Types.show t) n kind_variable) (local_name p n))
           u.locals)
       u;
     let rec drop pre l = match (pre, l) with x :: pr, y :: r when x = y -> drop pr r | _ -> l in
     List.iter
       (fun (full, _) ->
         let segs = segments full in
         if Base.is_prefix (init segs) current then add ?detail:(typ full) (last segs) kind_variable
         else match drop current segs with first :: _ :: _ -> add first kind_module | _ -> ())
       defs;
     List.iter
       (fun (n, (t, _)) ->
         match String.index_opt n '.' with
         | None -> add ?detail:t n kind_variable
         | Some k -> add (String.sub n 0 k) kind_module)
       initial);
  Obj [ ("isIncomplete", Bool false); ("items", Arr (List.rev !items)) ]

(* ---- formatting, and the quickfix ---- *)
let formatting path =
  let text = read_text path in
  match
    ignore (Driver.parse (Source.make path text));
    Fmt.format text
  with
  | out when out = text -> Arr []
  | out ->
    let cps = Cp.array text in
    Arr [ Obj [ ("range", range cps 0 (Array.length cps)); ("newText", Str out) ] ]
  | exception (Diag.Error _ | Stack_overflow) -> Null

(* E0119 is at the place where the `,` is missing *)
let code_actions params =
  let uri = Option.value (str (Json.path [ "textDocument"; "uri" ] params)) ~default:"" in
  let action d =
    let at = Json.path [ "range"; "start" ] d in
    let edit = Obj [ ("range", Obj [ ("start", at); ("end", at) ]); ("newText", Str ",") ] in
    Obj
      [ ("title", Str "Insert `,`"); ("kind", Str "quickfix"); ("diagnostics", Arr [ d ]); ("isPreferred", Bool true);
        ("edit", Obj [ ("changes", Obj [ (uri, Arr [ edit ]) ]) ]) ]
  in
  Json.path [ "context"; "diagnostics" ] params
  |> list
  |> List.filter (fun d -> member "code" d = Str "E0119")
  |> List.map action
  |> fun l -> Arr l

(* ---- messages ---- *)
let shut_down = ref false

let capabilities () =
  Obj
    [ ( "capabilities",
        Obj
          [ ("positionEncoding", Str (if !utf8 then "utf-8" else "utf-16"));
            ("textDocumentSync", Obj [ ("openClose", Bool true); ("change", Int 1); ("save", Bool true) ]);
            ("hoverProvider", Bool true); ("definitionProvider", Bool true);
            ("completionProvider", Obj [ ("triggerCharacters", Arr [ Str "." ]) ]);
            ("documentFormattingProvider", Bool true);
            ("codeActionProvider", Obj [ ("codeActionKinds", Arr [ Str "quickfix" ]) ]) ] );
      ("serverInfo", Obj [ ("name", Str "rana"); ("version", Str Driver.version) ]) ]

let handle msg =
  let id = member "id" msg and params = member "params" msg in
  let meth = Option.value (str (member "method" msg)) ~default:"" in
  let path () = absolute (path_of_uri (Option.value (str (Json.path [ "textDocument"; "uri" ] params)) ~default:"")) in
  let at_position f =
    check_dirty ();
    let p = path () in
    let number k = Option.value (int (Json.path [ "position"; k ] params)) ~default:0 in
    respond id (f p (offset (cps_of p) (number "line") (number "character")))
  in
  match meth with
  | "initialize" ->
    let offered = list (Json.path [ "capabilities"; "general"; "positionEncodings" ] params) in
    utf8 := List.mem (Str "utf-8") offered;
    respond id (capabilities ())
  | "initialized" -> ()
  | "shutdown" -> shut_down := true; respond id Null
  | "exit" -> raise (Quit (if !shut_down then 0 else 1))
  | "textDocument/didOpen" ->
    let p = path () in
    Hashtbl.replace docs p (Option.value (str (Json.path [ "textDocument"; "text" ] params)) ~default:"");
    Hashtbl.remove dirty p;
    check p
  | "textDocument/didChange" -> (
    let p = path () in
    match List.rev (list (member "contentChanges" params)) with
    | last :: _ -> Option.iter (fun t -> Hashtbl.replace docs p t; Hashtbl.replace dirty p ()) (str (member "text" last))
    | [] -> ())
  | "textDocument/didSave" -> Hashtbl.replace dirty (path ()) ()
  | "textDocument/didClose" -> let p = path () in Hashtbl.remove docs p; Hashtbl.remove dirty p
  | "textDocument/hover" -> at_position hover
  | "textDocument/definition" -> at_position definition
  | "textDocument/completion" -> at_position completion
  | "textDocument/formatting" -> respond id (formatting (path ()))
  | "textDocument/codeAction" -> respond id (code_actions params)
  | _ -> if id <> Null then respond_error id (-32601) ("method not found: " ^ meth)

(* no message stops the server: one that cannot be read is answered with -32700, a failure in handling one with -32603 *)
let receive body =
  let unreadable m = respond_error Null (-32700) ("parse error: " ^ m) in
  match Json.parse body with
  | exception Parse_error m -> unreadable m
  | exception (Stack_overflow | Out_of_memory) -> unreadable "nested too deeply"
  | msg -> (
    try handle msg with
    | (Quit _ | Rt.Output_failed _) as e -> raise e
    | e -> ( match member "id" msg with Null -> () | id -> respond_error id (-32603) (Printexc.to_string e)))

(* gives the exit code *)
let main ~write args =
  output := write;
  let delay =
    match args with "--delay" :: v :: _ -> Option.value (float_of_string_opt v) ~default:0.3 | _ -> 0.3
  in
  let rec loop () =
    (match take_message () with
     | Some Bad_header -> respond_error Null (-32700) "parse error: missing or invalid Content-Length"
     | Some (Body b) -> receive b
     | None ->
       if !at_end then raise (Quit (if !shut_down then 0 else 1));
       if Hashtbl.length dirty > 0 && not (!Platform.wait_input (Float.max 0. delay)) then check_dirty () else fill ());
    loop ()
  in
  try loop () with Quit code -> code
