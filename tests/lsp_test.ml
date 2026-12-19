(* Tests of rana lsp: send requests over standard input/output and check responses and notifications
   (initialization, diagnostics, hover, go to definition, completion, formatting, exit) *)
let rana = "../bin/rana.exe"
let fails = ref 0
let total = ref 0

let report name ok detail =
  incr total;
  if not ok then incr fails;
  Printf.printf "%s %s%s\n%!" (if ok then "ok  " else "FAIL") name (if ok then "" else " (" ^ detail ^ ")")

(* create the test files in a temporary folder *)
let dir = Filename.concat (Filename.get_temp_dir_name ()) (Printf.sprintf "rana_lsp_test_%d" (Unix.getpid ()))

let write rel text =
  let p = Filename.concat dir rel in
  let rec mk d = if not (Sys.file_exists d) then (mk (Filename.dirname d); Sys.mkdir d 0o755) in
  mk (Filename.dirname p);
  Out_channel.with_open_bin p (fun oc -> output_string oc text);
  p

let main_src =
  "Main: {\n\
  \  G: Geo,\n\
  \  ;;; the entry point\n\
  \  main: case (Some (G.area (G.sq 3)))\n\
  \    | Some n -> + n (helper 1)\n\
  \    | None -> 0,\n\
  \  helper: \\(x Num) . {\n\
  \    total: + x 1,\n\
  \    * total 2,\n\
  \  },\n\
   },\n"

let geo_src = "Geo: {\n  ;;; a square\n  sq: \\(x Num) . x,\n  ;;; area of a square\n  area: \\(x Num) . * x x,\n},\n"

(* line l (from 0) of text, and the byte offset of the k-th (from 0) occurrence of needle in it *)
let line_of text l = List.nth (String.split_on_char '\n' text) l

let col ?(k = 0) text l needle =
  let s = line_of text l and n = String.length needle in
  let rec go i k = if i + n > String.length s then failwith ("not found: " ^ needle) else if String.sub s i n = needle then (if k = 0 then i else go (i + 1) (k - 1)) else go (i + 1) k in
  go 0 k

(* ---- sending and receiving ---- *)
(* a server process; start_server starts a new session (the tests use several, one per position encoding) *)
let to_srv = ref stdout and from_srv = ref stdin

let start_server () =
  let r1, w1 = Unix.pipe () and r2, w2 = Unix.pipe () in
  let _ = Unix.create_process rana [| rana; "lsp"; "--delay"; "0" |] r1 w2 Unix.stderr in
  Unix.close r1; Unix.close w2;
  to_srv := Unix.out_channel_of_descr w1;
  from_srv := Unix.in_channel_of_descr r2

let send v =
  let body = Json.to_string v in
  output_string !to_srv (Printf.sprintf "Content-Length: %d\r\n\r\n%s" (String.length body) body);
  flush !to_srv

let recv () =
  let rec headers len =
    let l = String.trim (input_line !from_srv) in
    if l = "" then len
    else match String.split_on_char ':' l with [ k; v ] when String.lowercase_ascii k = "content-length" -> headers (int_of_string (String.trim v)) | _ -> headers len
  in
  let n = headers 0 in
  Json.parse (really_input_string !from_srv n)

let notes : Json.t list ref = ref []

let request id meth params =
  send (Json.Assoc [ ("jsonrpc", Json.String "2.0"); ("id", Json.Int id); ("method", Json.String meth); ("params", params) ]);
  let rec wait () = let m = recv () in if Json.member "id" m = Json.Int id then m else (notes := m :: !notes; wait ()) in
  wait ()

let notify meth params = send (Json.Assoc [ ("jsonrpc", Json.String "2.0"); ("method", Json.String meth); ("params", params) ])

(* wait for the diagnostics notification for uri *)
let diagnostics_for uri =
  let is_for m = Json.member "method" m = Json.String "textDocument/publishDiagnostics" && Json.path m [ "params"; "uri" ] = Json.String uri in
  let rec wait () =
    match List.find_opt is_for (List.rev !notes) with
    | Some m -> notes := List.filter (fun x -> x != m) !notes; (match Json.path m [ "params"; "diagnostics" ] with Json.List l -> l | _ -> [])
    | None -> notes := recv () :: !notes; wait ()
  in
  wait ()

let uri p = "file://" ^ p
let doc u = Json.Assoc [ ("uri", Json.String u) ]
let at u l c = Json.Assoc [ ("textDocument", doc u); ("position", Json.Assoc [ ("line", Json.Int l); ("character", Json.Int c) ]) ]
let open_doc u text = notify "textDocument/didOpen" (Json.Assoc [ ("textDocument", Json.Assoc [ ("uri", Json.String u); ("languageId", Json.String "rana"); ("version", Json.Int 1); ("text", Json.String text) ]) ])
let change u v text = notify "textDocument/didChange" (Json.Assoc [ ("textDocument", Json.Assoc [ ("uri", Json.String u); ("version", Json.Int v) ]); ("contentChanges", Json.List [ Json.Assoc [ ("text", Json.String text) ] ]) ])
let result m = Json.member "result" m
let str v = Option.value (Json.to_string_opt v) ~default:""
let hover_text m = str (Json.path m [ "result"; "contents"; "value" ])
let contains s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0
let def_at m = (str (Json.path m [ "result"; "uri" ]), Json.to_int_opt (Json.path m [ "result"; "range"; "start"; "line" ]), Json.to_int_opt (Json.path m [ "result"; "range"; "start"; "character" ]))
let labels m = match Json.path m [ "result"; "items" ] with Json.List l -> List.map (fun i -> (str (Json.member "label" i), str (Json.member "detail" i))) l | _ -> []

(* ---- positions in lines with emoji, full-width characters and characters outside the BMP ---- *)

(* line 0 a comment, lines 1-3 definitions, line 4 main. 😀 and 𝒳 are outside the BMP (4 bytes, 2 UTF-16 units), 全 and 角 are full-width (3 bytes, 1 unit) *)
let uni_src body = ";; 😀 全角 𝒳\na😀: 1,\n全角: \"😀𝒳\",\nf: \\(全 Num) (𝒳 Num) . + 𝒳 (+ 全 a😀),\nmain: + (f (length 全角) 1) " ^ body ^ ",\n"

(* UTF-16 code units of the first b bytes of s *)
let units16 s b =
  let n = ref 0 and i = ref 0 in
  while !i < b do
    let c = Char.code s.[!i] in
    let len = if c < 0x80 then 1 else if c < 0xE0 then 2 else if c < 0xF0 then 3 else 4 in
    n := !n + (if len = 4 then 2 else 1);
    i := !i + len
  done;
  !n

(* a new session that offers offered as positionEncodings *)
let unicode_session ~id offered =
  start_server ();
  let enc = if List.mem "utf-8" offered then "utf-8" else "utf-16" in
  (* the column of byte offset b in line l of text, in the negotiated encoding *)
  let c text l b = if enc = "utf-8" then b else units16 (line_of text l) b in
  let name s = Printf.sprintf "%s (%s)" s enc in
  let caps = Json.Assoc [ ("general", Json.Assoc [ ("positionEncodings", Json.List (List.map (fun e -> Json.String e) offered)) ]) ] in
  let r = request id "initialize" (Json.Assoc [ ("capabilities", caps) ]) in
  report (name "initialize: positionEncoding") (Json.path r [ "result"; "capabilities"; "positionEncoding" ] = Json.String enc) (Json.to_string r);
  notify "initialized" (Json.Assoc []);
  let src = uni_src "0" in
  let u = uri (write (Printf.sprintf "uni_%s/u.rncl" enc) src) in
  open_doc u src;
  report (name "unicode: no diagnostics") (diagnostics_for u = []) "";
  (* hover on a😀 in line 3 (after 全 and 𝒳) *)
  let h = hover_text (request (id + 1) "textDocument/hover" (at u 3 (c src 3 (col src 3 "a😀")))) in
  report (name "unicode: hover after non-ASCII characters") (contains h "a😀: Num") h;
  (* the use of 𝒳 in line 3 goes to its parameter in the same line *)
  let rd = def_at (request (id + 2) "textDocument/definition" (at u 3 (c src 3 (col ~k:1 src 3 "𝒳")))) in
  report (name "unicode: definition in the same line") (rd = (u, Some 3, Some (c src 3 (col src 3 "𝒳")))) "";
  let rd = def_at (request (id + 3) "textDocument/definition" (at u 4 (c src 4 (col src 4 "全角")))) in
  report (name "unicode: definition of a full-width name") (rd = (u, Some 2, Some 0)) "";
  (* diagnostic: nothing in line 4 *)
  let bad = uni_src "nothing" in
  change u 2 bad;
  let d = diagnostics_for u in
  let range_is d (l1, c1) (l2, c2) =
    Json.path d [ "range"; "start" ] = Json.Assoc [ ("line", Json.Int l1); ("character", Json.Int c1) ]
    && Json.path d [ "range"; "end" ] = Json.Assoc [ ("line", Json.Int l2); ("character", Json.Int c2) ]
  in
  let nb = col bad 4 "nothing" in
  report (name "unicode: diagnostic range") (List.exists (fun d -> range_is d (4, c bad 4 nb) (4, c bad 4 (nb + 7))) d) (Json.to_string (Json.List d));
  (* completion: the cursor right after a😀 at the end of the line; the edit replaces a😀 *)
  let typing = String.concat "\n" (List.filteri (fun i _ -> i < 4) (String.split_on_char '\n' src)) ^ "\nmain: + (length 全角) a😀" in
  change u 3 typing;
  let e = String.length (line_of typing 4) in
  let m = request (id + 4) "textDocument/completion" (at u 4 (c typing 4 e)) in
  let items = match Json.path m [ "result"; "items" ] with Json.List l -> l | _ -> [] in
  let it = List.find_opt (fun i -> str (Json.member "label" i) = "a😀") items in
  report (name "unicode: completion and its edit range")
    (match it with Some i -> range_is (Json.member "textEdit" i) (4, c typing 4 (col typing 4 "a😀")) (4, c typing 4 e) | None -> false)
    (Json.to_string m);
  (* formatting: the edit covers the whole document; the last line has no line break *)
  let ugly = "main  :  (length  \"全角😀\") ," in
  change u 4 ugly;
  let r = request (id + 5) "textDocument/formatting" (Json.Assoc [ ("textDocument", doc u) ]) in
  report (name "unicode: formatting range and text")
    (match result r with
    | Json.List [ e ] -> range_is e (0, 0) (0, c ugly 0 (String.length ugly)) && str (Json.member "newText" e) = "main: (length \"全角😀\"),\n"
    | _ -> false)
    (Json.to_string r);
  ignore (request (id + 6) "shutdown" Json.Null);
  notify "exit" Json.Null;
  ignore (Unix.wait ())

let () =
  start_server ();
  let main_p = write "proj/main.rncl" main_src and geo_p = write "proj/geo.rncl" geo_src in
  let single_p = write "single/a.rncl" "x: 1,\nmain: + x 1,\n" in
  let mu = uri main_p and gu = uri geo_p and su = uri single_p in
  let m = main_src in
  (* initialization *)
  let r = request 1 "initialize" (Json.Assoc [ ("capabilities", Json.Assoc []) ]) in
  let caps = Json.path r [ "result"; "capabilities" ] in
  report "initialize: has hover, definition, completion, formatting and code actions"
    (List.for_all (fun k -> Json.member k caps <> Json.Null) [ "hoverProvider"; "definitionProvider"; "completionProvider"; "documentFormattingProvider"; "codeActionProvider" ])
    (Json.to_string r);
  report "initialize: positionEncoding is utf-16 when the client offers none" (Json.path caps [ "positionEncoding" ] = Json.String "utf-16") (Json.to_string r);
  report "initialize: serverInfo name" (Json.path r [ "result"; "serverInfo"; "name" ] = Json.String "rana") (Json.to_string r);
  notify "initialized" (Json.Assoc []);
  (* diagnostics: opening a file of a folder with several sources checks every source of the folder *)
  open_doc mu main_src;
  let dm = diagnostics_for mu and dg = diagnostics_for gu in
  report "diagnostics: program without errors" (dm = [] && dg = []) (Json.to_string (Json.List (dm @ dg)));
  (* unsaved changes are checked too. The code is in code *)
  let broken = String.concat "\n" (List.mapi (fun i l -> if i = 8 then "    * total nothing," else l) (String.split_on_char '\n' main_src)) in
  change mu 2 broken;
  let d = diagnostics_for mu in
  let code_of d = str (Json.member "code" d) in
  report "diagnostics: error in unsaved change has code E0447" (List.exists (fun d -> code_of d = "E0447") d) (Json.to_string (Json.List d));
  report "diagnostics: position (nothing on line 9)"
    (List.exists (fun d -> Json.path d [ "range"; "start"; "line" ] = Json.Int 8 && Json.path d [ "range"; "start"; "character" ] = Json.Int (col broken 8 "nothing")) d)
    (Json.to_string (Json.List d));
  ignore (diagnostics_for gu);
  change mu 3 main_src;
  report "diagnostics: cleared after the fix" (diagnostics_for mu = []) "";
  ignore (diagnostics_for gu);
  (* N115: bindings outside a namespace in two files are E0615; the first binding of the other file is its relatedInformation *)
  let extra = write "proj/extra.rncl" "c: 3,\n" in
  change mu 4 "b: 2,\n";
  let d = diagnostics_for mu in
  report "diagnostics: E0615 with the other file as relatedInformation"
    (List.exists
       (fun d ->
         code_of d = "E0615"
         && Json.path d [ "range"; "start"; "line" ] = Json.Int 0
         &&
         match Json.member "relatedInformation" d with
         | Json.List [ r ] ->
             str (Json.path r [ "location"; "uri" ]) = uri extra
             && Json.path r [ "location"; "range"; "start"; "line" ] = Json.Int 0
             && str (Json.member "message" r) = "the bindings outside a namespace of the other file begin here"
         | _ -> false)
       d)
    (Json.to_string (Json.List d));
  Sys.remove extra;
  change mu 5 main_src;
  report "diagnostics: cleared after E0615" (diagnostics_for mu = []) "";
  ignore (diagnostics_for gu);
  (* warnings carry codes too. Single-source mode *)
  open_doc su "not: \\(b Bool) . b,\nmain: not True,\n";
  let d = diagnostics_for su in
  report "diagnostics: warning W0004 in a single source (severity 2)"
    (List.exists (fun d -> code_of d = "W0004" && Json.member "severity" d = Json.Int 2) d)
    (Json.to_string (Json.List d));
  (* N113: E0616 is at the explicit Main, and the first binding outside a namespace is its relatedInformation *)
  change su 9 "x: 1,\ny: 2,\nMain: { z: 3, },\n";
  let d = diagnostics_for su in
  report "diagnostics: E0616 at Main with the loose bindings as relatedInformation"
    (List.exists
       (fun d ->
         code_of d = "E0616"
         && Json.path d [ "range"; "start"; "line" ] = Json.Int 2
         &&
         match Json.member "relatedInformation" d with
         | Json.List [ r ] ->
             Json.path r [ "location"; "range"; "start"; "line" ] = Json.Int 0
             && Json.path r [ "location"; "range"; "start"; "character" ] = Json.Int 0
             && str (Json.path r [ "location"; "uri" ]) = su
             && str (Json.member "message" r) = "the bindings outside a namespace begin here"
         | _ -> false)
       d)
    (Json.to_string (Json.List d));
  (* N121: the hint of S4 is relatedInformation of the original error (E0296), at the binding *)
  change su 30 "type Rect: | Rect Num Num,\nr: Rect 1 1,\n";
  let d = diagnostics_for su in
  report "diagnostics: the S4 hint is relatedInformation of E0296"
    (List.exists
       (fun d ->
         code_of d = "E0296"
         &&
         match Json.member "relatedInformation" d with
         | Json.List [ r ] ->
             Json.path r [ "location"; "range"; "start"; "line" ] = Json.Int 1
             && Json.path r [ "location"; "range"; "start"; "character" ] = Json.Int 0
             && str (Json.member "message" r)
                = "`r: Rect 1 1` is read as a type annotation, because its right side starts with a type name; if it is meant as a value, wrap the right side in parentheses: `r: (Rect 1 1)`"
         | _ -> false)
       d)
    (Json.to_string (Json.List d));
  (* quickfix for a missing `,` (E0119): insert `,` at the end of the item, before the line break *)
  change su 10 "x: 1\nmain: + x 1,\n";
  let d = diagnostics_for su in
  let fix = request 19 "textDocument/codeAction" (Json.Assoc [ ("textDocument", doc su); ("range", Json.Assoc [ ("start", Json.Assoc [ ("line", Json.Int 0); ("character", Json.Int 0) ]); ("end", Json.Assoc [ ("line", Json.Int 0); ("character", Json.Int 0) ]) ]); ("context", Json.Assoc [ ("diagnostics", Json.List d) ]) ]) in
  report "code action: E0119 gives a quickfix that inserts `,` after the item"
    (List.exists (fun d -> code_of d = "E0119") d
    &&
    match result fix with
    | Json.List [ a ] -> (
        Json.member "kind" a = Json.String "quickfix"
        &&
        match Json.path a [ "edit"; "changes"; su ] with
        | Json.List [ e ] ->
            str (Json.member "newText" e) = ","
            && Json.path e [ "range"; "start" ] = Json.Assoc [ ("line", Json.Int 0); ("character", Json.Int 4) ]
            && Json.path e [ "range"; "end" ] = Json.Assoc [ ("line", Json.Int 0); ("character", Json.Int 4) ]
        | _ -> false)
    | _ -> false)
    (Json.to_string fix);
  report "code action: no quickfix for other diagnostics"
    (result (request 20 "textDocument/codeAction" (Json.Assoc [ ("textDocument", doc su); ("context", Json.Assoc [ ("diagnostics", Json.List [ Json.Assoc [ ("code", Json.String "E0447") ] ]) ]) ])) = Json.List [])
    "";
  (* hover *)
  let h = hover_text (request 2 "textDocument/hover" (at mu 3 (col m 3 "area"))) in
  report "hover: type and docs of a name through a namespace alias" (contains h "Geo.area: Num -> Num" && contains h "area of a square") h;
  let h = hover_text (request 3 "textDocument/hover" (at mu 8 (col m 8 "total"))) in
  report "hover: type of a binding inside an expression" (contains h "total: Num") h;
  let h = hover_text (request 4 "textDocument/hover" (at mu 4 (col m 4 "n ("))) in
  report "hover: pattern variable" (contains h "n: Num") h;
  let h = hover_text (request 5 "textDocument/hover" (at mu 3 2)) in
  report "hover: type and ;;; docs of a defined name" (contains h "Main.main: Num" && contains h "the entry point") h;
  let h = hover_text (request 6 "textDocument/hover" (at mu 4 (col m 4 "+"))) in
  report "hover: initial-environment name" (contains h "+: _a -> _a -> _a") h;
  (* go to definition *)
  let rd = def_at (request 7 "textDocument/definition" (at mu 3 (col m 3 "area"))) in
  report "definition: namespace name in another file (through a namespace alias)" (rd = (gu, Some 4, Some 2)) "";
  let rd = def_at (request 8 "textDocument/definition" (at mu 4 (col m 4 "helper"))) in
  report "definition: name in the same namespace" (rd = (mu, Some 6, Some 2)) "";
  let rd = def_at (request 9 "textDocument/definition" (at mu 8 (col m 8 "total"))) in
  report "definition: binding inside an expression" (rd = (mu, Some 7, Some 4)) "";
  let rd = def_at (request 10 "textDocument/definition" (at mu 4 (col m 4 "n ("))) in
  report "definition: pattern variable" (rd = (mu, Some 4, Some (col m 4 "n -"))) "";
  report "definition: null for an initial-environment name" (result (request 11 "textDocument/definition" (at mu 4 (col m 4 "+"))) = Json.Null) "";
  (* completion *)
  let typing = String.concat "\n" (List.mapi (fun i l -> if i = 8 then "    List.ma" else l) (String.split_on_char '\n' main_src)) in
  change mu 6 typing;
  let ls = labels (request 12 "textDocument/completion" (at mu 8 11)) in
  report "completion: List. lists List.* with types"
    (List.mem ("List.map-with-index", "(Num -> a -> b) -> List a -> List b") ls && List.for_all (fun (l, _) -> String.length l > 5 && String.sub l 0 5 = "List.") ls)
    (String.concat " " (List.map (fun (a, b) -> a ^ "=" ^ b) ls));
  let ls = labels (request 13 "textDocument/completion" (at mu 8 4)) in
  report "completion: names visible at the position (local bindings, same namespace, initial environment, namespaces)"
    (List.mem_assoc "total" ls && List.mem_assoc "helper" ls && List.mem_assoc "List" ls && List.mem_assoc "Geo" ls && List.mem ("not", "Bool -> Bool") ls)
    (String.concat " " (List.map (fun (a, b) -> a ^ "=" ^ b) ls));
  let ls = labels (request 14 "textDocument/completion" (at mu 3 (col m 3 "G.a" + 2))) in
  report "completion: namespace alias G." (List.mem ("G.area", "Num -> Num") ls && List.mem_assoc "G.sq" ls) (String.concat " " (List.map fst ls));
  change mu 7 main_src;
  (* formatting *)
  let ugly = "x  :   1,\nmain :  (+ x  1)  ,\n" in
  change su 2 ugly;
  let r = request 15 "textDocument/formatting" (Json.Assoc [ ("textDocument", doc su); ("options", Json.Assoc [ ("tabSize", Json.Int 2); ("insertSpaces", Json.Bool true) ]) ]) in
  let edits = match result r with Json.List l -> l | _ -> [] in
  report "formatting: same result as rana fmt" (match edits with [ e ] -> str (Json.member "newText" e) = "x: 1,\nmain: (+ x 1),\n" | _ -> false) (Json.to_string r);
  report "formatting: null on a syntax error" (change su 3 "main: (1"; result (request 16 "textDocument/formatting" (Json.Assoc [ ("textDocument", doc su) ])) = Json.Null) "";
  (* program detection: a file in a subfolder, a file whose name starts with `_` and a file alone in its folder are single sources *)
  let sub = uri (write "proj/sub/x.rncl" "main: + y 1,\ny: 2,\n") in
  open_doc sub "main: + y 1,\ny: 2,\n";
  report "program: a file in a subfolder is not read with the folder above, so it is a single source" (diagnostics_for sub = []) "";
  let h = hover_text (request 30 "textDocument/hover" (at sub 0 9)) in
  report "program: hover in that single source" (contains h "Main.y: Num") h;
  let pa = write "proj2/a.rncl" "Main: {\n  main: 1,\n},\n" in
  let _ = write "proj2/b.rncl" "Lib: {\n  z: 2,\n},\n" in
  let pc = write "proj2/_c.rncl" "main: + z 1,\nz: 2,\n" in
  open_doc (uri pc) "main: + z 1,\nz: 2,\n";
  report "program: a file whose name starts with `_` is a single source" (diagnostics_for (uri pc) = []) "";
  open_doc (uri pa) "Main: {\n  main: 1,\n},\n";
  report "program: the files of a folder are checked together (loose bindings in two files are an error)"
    (diagnostics_for (uri pa) = []
    && (change (uri pa) 2 "main: 1,\n"; diagnostics_for (uri pa) = [])
    && (ignore (write "proj2/0.rncl" "y: 2,\n"); change (uri pa) 3 "main: y,\n"; List.exists (fun d -> code_of d = "E0615") (diagnostics_for (uri pa))))
    "";
  (* A60: the folders of `libs` are part of the program: names defined there are found, errors there are reported there *)
  let lib = write "proj3/lib/l.rncl" "Lib: {\n  twice: \\(x Num). * x 2,\n},\n" in
  let app_src = "project { entry: Main.main, libs: [\"../lib\"], },\nmain: Lib.twice 21,\n" in
  let app = uri (write "proj3/app/main.rncl" app_src) in
  open_doc app app_src;
  report "libs: no diagnostics for a program using a library" (diagnostics_for app = [] && diagnostics_for (uri lib) = []) "";
  let rd = def_at (request 40 "textDocument/definition" (at app 1 (col app_src 1 "twice"))) in
  report "libs: definition of a name of a library" (rd = (uri lib, Some 1, Some 2)) (let a, _, _ = rd in a);
  let h = hover_text (request 41 "textDocument/hover" (at app 1 (col app_src 1 "twice"))) in
  report "libs: hover on a name of a library" (contains h "Num -> Num") h;
  ignore (write "proj3/lib/l.rncl" "Lib: {\n  twice: \\(x Num). * x \"2\",\n},\n");
  change app 2 (app_src ^ "\n");
  let ds = diagnostics_for (uri lib) in
  report "libs: an error in a library is reported in the library's file" (List.exists (fun d -> code_of d = "E0403") ds) (String.concat ";" (List.map Json.to_string ds));
  (* unknown requests are errors; exit *)
  report "unknown request gives -32601" (Json.path (request 17 "foo/bar" Json.Null) [ "error"; "code" ] = Json.Int (-32601)) "";
  report "shutdown" (result (request 18 "shutdown" Json.Null) = Json.Null) "";
  notify "exit" Json.Null;
  let _, st = Unix.wait () in
  report "exit gives exit code 0" (st = Unix.WEXITED 0) "";
  unicode_session ~id:100 [ "utf-8"; "utf-16" ];
  unicode_session ~id:200 [ "utf-16" ];
  Printf.printf "lsp: %d/%d passed\n" (!total - !fails) !total;
  if !fails > 0 then exit 1
