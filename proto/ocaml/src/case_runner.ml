(* Runs test cases written like tests/cases: the first `;; expect: ` or `;; error: ` line, or the `;; out: ` lines, give
   the expected result; `;; warning: ` lines require warnings. A folder is a project folder (its main.rana holds the
   directives). The same rules as rana.CaseRunner of the Scala implementation. *)
let starts p s = String.starts_with ~prefix:p s
let drop p s = String.sub s (String.length p) (String.length s - String.length p)

let is_code w =
  String.length w = 5 && String.contains "EWR" w.[0] && Lexer.string_forall Numlit.is_dec (String.sub w 1 4)

let replace_all from to_ s = String.concat to_ (Text_fns.split_bytes from s)

(* {VERSION} and {LANGUAGE_VERSION} in the tests, so that no expected result holds a version *)
let fill_version s =
  replace_all "{LANGUAGE_VERSION}" Driver.version_mp (replace_all "{VERSION}" Driver.version s)

(* the escapes \xff, \n, \r, \t, \\ *)
let unescape s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i < n then
      if s.[i] = '\\' && i + 1 < n then
        match s.[i + 1] with
        | 'x' when i + 3 < n ->
          Buffer.add_char b (Char.chr ((Numlit.digit s.[i + 2] * 16) + Numlit.digit s.[i + 3]));
          go (i + 4)
        | c ->
          Buffer.add_char b (match c with 'n' -> '\n' | 'r' -> '\r' | 't' -> '\t' | c -> c);
          go (i + 2)
      else begin Buffer.add_char b s.[i]; go (i + 1) end
  in
  go 0;
  Buffer.contents b

type result = Output of string | Failed of string * string (* the code, the rendered error *)

let render_warnings ws = List.map (fun (w : Diag.warn) -> (w.wcode, Diag.render_warn w)) ws

(* what the program shows or writes, and its warnings. Io.exit adds `[exit N]` *)
let run_sources sources base input args mode =
  let warns = ref [] in
  let buf = Buffer.create 256 in
  let written () = Prims.chomp_lf (Buffer.contents buf) in
  let result =
    try
      let l = Driver.load sources base mode in
      warns := render_warnings l.warnings;
      let pos = ref 0 in
      let upto stop = let s = String.sub input !pos (stop - !pos) in pos := stop; s in
      Rt.out := Buffer.add_string buf;
      Rt.err := (fun s -> Buffer.add_string buf "[stderr] "; Buffer.add_string buf s);
      Rt.read_line :=
        (fun () ->
          if !pos >= String.length input then None
          else
            match String.index_from_opt input !pos '\n' with
            | Some e -> Some (upto (e + 1))
            | None -> Some (upto (String.length input)));
      Rt.read_all := (fun () -> upto (String.length input));
      Rt.args := args;
      match mode with
      | Driver.Check -> Output (Driver.format_report l)
      | Test -> Output (Driver.format_tests (Driver.run_tests l))
      | Run | Serve -> (
        match Driver.run_entry l with
        | Shown s -> Output s
        | Ran -> Output (written ())
        | exception Diag.Runtime (code, msg) -> Failed (code, Diag.render_runtime code msg)
        | exception ((Rt.Exit_code _ | Rt.Entry_failed _) as e) ->
          let code = match e with Rt.Entry_failed m -> !Rt.err ("failed: " ^ m ^ "\n"); 1 | Rt.Exit_code n -> n | _ -> 1 in
          let w = written () in
          Output ((if w = "" then "" else w ^ "\n") ^ Printf.sprintf "[exit %d]" code))
    with
    | Diag.Error e ->
      warns := render_warnings e.warnings;
      Failed (e.code, Diag.render_err e)
    | Stack_overflow -> Failed ("E0601", "nested too deeply")
  in
  (result, !warns)

let rec strip_bom s = if starts "\xef\xbb\xbf" s then strip_bom (drop "\xef\xbb\xbf" s) else s

let run_case path =
  let is_dir = Platform.is_dir path in
  let main = if is_dir then Platform.join path "main.rana" else path in
  let text = strip_bom (fill_version (Cp.decode_lossy (Platform.read_bytes main))) in
  let lines =
    List.map (fun l -> if starts ";;; " l then String.sub l 1 (String.length l - 1) else l) (String.split_on_char '\n' text)
  in
  let values p = List.filter_map (fun l -> if starts p l then Some (drop p l) else None) lines in
  let has l = List.mem l lines in
  let base = if is_dir then path else Platform.dir_of path in
  let result, warns =
    match
      List.map
        (fun f -> (Filename.basename f, fill_version (Driver.decode f (Platform.read_bytes f))))
        (if is_dir then Platform.source_files path else [ path ])
    with
    | exception Diag.Error e -> (Failed (e.code, Diag.render_err e), [])
    | sources ->
      let stdin =
        List.filter_map
          (fun l ->
            if starts ";; stdin: " l then Some (drop ";; stdin: " l)
            else if starts ";; stdin-esc: " l then Some (unescape (drop ";; stdin-esc: " l))
            else None)
          lines
      in
      let input = String.concat "\n" stdin ^ if stdin = [] || has ";; stdin-noeol" then "" else "\n" in
      let args =
        List.concat_map
          (fun l -> List.filter (( <> ) "") (String.split_on_char ' ' (unescape l)))
          (values ";; args: ")
      in
      let mode : Driver.mode =
        if has ";; mode: test" then Test else if has ";; mode: check" then Check else Run
      in
      run_sources sources base input (List.map Cp.decode_lossy args) mode
  in
  let show = function Output s -> "output " ^ s | Failed (_, e) -> "error " ^ e in
  let contains part s = Text_fns.find part s 0 >= 0 in
  let matches want (code, text) = if is_code want then want = code else contains want text in
  let missing = List.filter (fun w -> not (List.exists (matches w) warns)) (values ";; warning: ") in
  let reported () = String.concat " / " (List.map snd warns) in
  let outs = values ";; out: " in
  let first = List.find_opt (fun l -> starts ";; expect: " l || starts ";; error: " l) lines in
  if has ";; no-warning" && warns <> [] then (false, "expected no warnings but got: " ^ reported ())
  else if missing <> [] then
    (false, Printf.sprintf "warning %s was not reported (reported: %s)" (String.concat ", " missing) (reported ()))
  else if outs <> [] then
    let want = String.concat "\n" outs in
    (result = Output want, Printf.sprintf "expected\n%s\nactual\n%s" want (show result))
  else
    match first with
    | Some l when starts ";; expect: " l ->
      let want = drop ";; expect: " l in
      (result = Output want, Printf.sprintf "expected %s / actual %s" want (show result))
    | Some l ->
      let want = drop ";; error: " l in
      let notes = List.map (fun n -> ": note: " ^ n) (values ";; note: ") in
      ( (match result with
        | Failed (code, text) -> matches want (code, text) && List.for_all (fun n -> contains n text) notes
        | Output _ -> false),
        Printf.sprintf "expected error %s / actual %s" want (show result) )
    | None -> (false, "no ;; expect: or ;; error: (or ;; out: lines)")

let main dir prefix =
  let files =
    List.filter
      (fun f ->
        starts prefix f && (String.ends_with ~suffix:".rana" f || Platform.exists (dir ^ "/" ^ f ^ "/main.rana")))
      (List.sort String.compare (Array.to_list (Sys.readdir dir)))
  in
  let out = print_string in
  let failed = ref 0 in
  List.iter
    (fun f ->
      let ok, msg = try run_case (dir ^ "/" ^ f) with e -> (false, "crash: " ^ Printexc.to_string e) in
      if ok then out (Printf.sprintf "ok   %s\n" f)
      else begin
        incr failed;
        out (Printf.sprintf "FAIL %s\n     %s\n" f msg)
      end;
      flush stdout)
    files;
  let n = List.length files in
  out (Printf.sprintf "%d/%d passed\n" (n - !failed) n)
