(* The command line: rana [run|check|test] [FILE|DIR [ARG...] | -e SOURCE], rana cases DIR [PREFIX], rana --version.
   Exit codes: 1 for failed tests, 2 for errors before evaluation, 3 for runtime failures, n for `Io.exit n`. *)

let usage =
  "usage: rana [run|check|test] [FILE | DIR [ARG...] | -e SOURCE]\n       rana cases DIR [PREFIX]\n       rana --version"

let errln s = flush stdout; prerr_endline s

let cli_error code msg =
  errln (Printf.sprintf "error [%s]: %s" code (Diag.escape msg));
  exit 2

let set_io () =
  Rt.out := print_string;
  Rt.err := (fun s -> flush stdout; prerr_string s; flush stderr);
  (* a last line without a line feed is given without one *)
  Rt.read_line :=
    (fun () ->
      flush stdout;
      let b = Buffer.create 80 in
      let rec go () =
        match In_channel.input_char stdin with
        | Some '\n' -> Buffer.add_char b '\n'
        | Some c -> Buffer.add_char b c; go ()
        | None -> ()
      in
      go ();
      if Buffer.length b = 0 then None else Some (Buffer.contents b));
  Rt.read_all := (fun () -> flush stdout; In_channel.input_all stdin)

let run mode sources base args =
  let warn = List.iter (fun w -> errln (Diag.render_warn w)) in
  set_io ();
  Rt.args := args;
  let code =
    try
      let l = Driver.load sources base mode in
      let code =
        match mode with
        | Driver.Check -> print_endline (Driver.format_report l); 0
        | Test ->
          let rs = Driver.run_tests l in
          print_endline (Driver.format_tests rs);
          if List.exists (fun (r : Driver.test_result) -> r.crashed) rs then 3
          else if List.exists (fun (r : Driver.test_result) -> not r.passed) rs then 1
          else 0
        | Run -> ( match Driver.run_entry l with Shown s -> print_endline s; 0 | Ran -> 0)
      in
      Driver.phase "run";
      warn l.warnings;
      code
    with
    | Rt.Exit_code n -> n
    | Diag.Error e -> warn e.warnings; errln (Diag.render_err e); 2
    | Diag.Runtime (code, msg) -> errln (Diag.render_runtime code msg); 3
  in
  flush stdout;
  exit code

let read files =
  List.map
    (fun f ->
      match Platform.read_bytes f with
      | b -> (f, Driver.decode f b)
      | exception Sys_error m -> cli_error "E0803" ("cannot read the file: " ^ m))
    files

let default_max_memory () =
  (* half of the physical memory, where it is known *)
  try
    In_channel.with_open_bin "/proc/meminfo" (fun c ->
        match In_channel.input_line c with
        | Some l -> Scanf.sscanf l "MemTotal: %f" (fun kb -> kb *. 512.)
        | None -> 0.)
  with _ ->
    (* wasmtime's heap ends at 4 GiB, and its collector copies, so less than half of that can be in use *)
    if Sys.backend_type = Native then 0. else 1e9

(* a number of bytes, optionally with K, M or G; `none` is no limit *)
let parse_size s =
  let n = String.length s in
  let unit_ =
    if n = 0 then 1. else match s.[n - 1] with 'K' -> 1024. | 'M' -> 1048576. | 'G' -> 1073741824. | _ -> 1.
  in
  let digits = if unit_ = 1. then s else String.sub s 0 (n - 1) in
  if s = "none" then Some 0.
  else if digits <> "" && String.for_all (fun c -> c >= '0' && c <= '9') digits then Some (float_of_string digits *. unit_)
  else None

let main () =
  Driver.phases := Sys.getenv_opt "RANA_PHASES" <> None;
  Driver.phase "start";
  let args = List.tl (Array.to_list Sys.argv) in
  let mode, rest =
    match args with
    | "run" :: r -> (Driver.Run, r)
    | "check" :: r -> (Check, r)
    | "test" :: r -> (Test, r)
    | r -> (Run, r)
  in
  Rt.max_memory :=
    (match Sys.getenv_opt "RANA_MAX_MEMORY" with
     | None -> default_max_memory ()
     | Some s -> (
       match parse_size s with Some n -> n | None -> cli_error "E0802" ("invalid size in RANA_MAX_MEMORY: " ^ s)));
  Machine.count_live := Sys.getenv_opt "RANA_COUNT_LIVE" <> None || (Sys.backend_type <> Native && !Rt.host_heap = None);
  (* Built-ins that evaluate their arguments (Text.join, inspect, ...) use the host stack, as do the parser and the
     checker. 64 MiB is also what the tests of the Scala implementation run with; the default, 1 GiB, is reached very
     slowly since every minor collection scans the stack *)
  Gc.set { (Gc.get ()) with stack_limit = 64 * 1024 * 1024 / (Sys.word_size / 8) };
  let load f = try f () with Diag.Error e -> errln (Diag.render_err e); exit 2 in
  match rest with
  | [ "--version" ] -> print_endline (Printf.sprintf "rana %s (%s)" Driver.version Driver.language_label)
  | "cases" :: dir :: r -> Case_runner.main dir (match r with p :: _ -> p | [] -> "")
  | "-e" :: src :: args ->
    run mode [ ("<repl>", "project { entry: Main.repl-input, },\nrepl-input: (\n" ^ src ^ "\n),\n") ] "." args
  | f :: args when f <> "" && f.[0] <> '-' ->
    let files, base = if Platform.is_dir f then (Platform.source_files f, f) else ([ f ], Platform.dir_of f) in
    if files = [] then cli_error "E0804" "no .rana files to load";
    run mode (load (fun () -> read files)) base args
  | _ -> errln usage; exit 2
