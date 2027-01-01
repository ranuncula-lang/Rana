(* The command line, as in rana.Main of the Scala implementation.
   `rana cases DIR [PREFIX]` runs test cases, `rana fmt-cases FILE...` checks the formatter.
   Exit codes: 1 for failed tests, 2 for errors before evaluation, 3 for runtime failures, n for `Io.exit n`. *)

let usage =
  "usage: rana [run|check|test] [--max-memory SIZE] [FILE [ARG...] | -e SOURCE [ARG...] | -- ARG...]\n       rana fmt \
   [--check] [FILE...]\n       rana doc [--prelude] [--with-private] [FILE...]\n       rana serve [OPTION...] [FILE | DIR]\n       rana bundle --target workers [OPTION...] [FILE | DIR]\n       rana repl\n       rana lsp\n       rana cases DIR [PREFIX]\n       rana --version"

(* a failed write is not an error that a program can handle *)
let write stream chan s =
  try output_string chan s; flush chan
  with Sys_error m -> raise (Rt.Output_failed (stream, m))

(* each write goes out at once: a line printed before a long computation is seen before its end *)
let print = write "standard output" stdout
let print_err = write "standard error" stderr
let outln s = print (s ^ "\n")
let errln s = print_err (s ^ "\n")

let cli_error ?(head = "error") ?usage code msg =
  errln (Printf.sprintf "%s [%s]: %s" head code (Diag.escape msg));
  Option.iter errln usage;
  exit 2

let unknown_option usage args =
  match List.find_opt (String.starts_with ~prefix:"-") args with
  | Some a -> cli_error ~usage "E0801" ("unknown option: " ^ a)
  | None -> ()

let set_io () =
  Rt.out := print;
  Rt.err := print_err;
  (* a last line without a line feed is given without one *)
  Rt.read_line :=
    (fun () ->
      let b = Buffer.create 80 in
      let rec go () =
        match In_channel.input_char stdin with
        | Some '\n' -> Buffer.add_char b '\n'
        | Some c -> Buffer.add_char b c; go ()
        | None -> ()
      in
      go ();
      if Buffer.length b = 0 then None else Some (Buffer.contents b));
  Rt.read_all := (fun () -> In_channel.input_all stdin)

(* f, which gives the exit code; its failures as the end of the process *)
let finish f =
  exit
    (match f () with
     | code -> code
     | exception Rt.Exit_code n -> n
     | exception Rt.Entry_failed msg -> errln ("failed: " ^ msg); 1
     | exception Diag.Error e -> List.iter (fun w -> errln (Diag.render_warn w)) e.warnings; errln (Diag.render_err e); 2
     | exception Diag.Runtime (code, msg) -> errln (Diag.render_runtime code msg); 3)

let run mode sources base =
  let l = Driver.load sources base mode in
  let code =
    match mode with
    | Driver.Check -> outln (Driver.format_report l); 0
    | Test ->
      let rs = Driver.run_tests l in
      outln (Driver.format_tests rs);
      if List.exists (fun (r : Driver.test_result) -> r.crashed) rs then 3
      else if List.exists (fun (r : Driver.test_result) -> not r.passed) rs then 1
      else 0
    | Run | Serve -> ( match Driver.run_entry l with Shown s -> outln s; 0 | Ran -> 0)
  in
  Driver.phase "run";
  List.iter (fun w -> errln (Diag.render_warn w)) l.warnings;
  code

let read files =
  List.map
    (fun f ->
      match Platform.read_bytes f with
      | b -> (f, Driver.decode f b)
      | exception Sys_error m -> cli_error "E0803" ("cannot read the file: " ^ m))
    files

(* The same on every host. An endless recursion ends with R0001 when it gets here. wasmtime's heap ends at 4 GiB and its
   collector copies, so the WASI version could not go much higher *)
let default_max_memory = 1e9

(* a whole number of bytes, at least 1024, optionally with K, M or G; `none` is no limit. The largest is the one of the
   Scala version, 2^62 - 1 *)
let parse_size ?(least = 1024L) s =
  let n = String.length s in
  let unit_, digits =
    match if n = 0 then ' ' else s.[n - 1] with
    | 'K' -> (1024L, String.sub s 0 (n - 1))
    | 'M' -> (1048576L, String.sub s 0 (n - 1))
    | 'G' -> (1073741824L, String.sub s 0 (n - 1))
    | _ -> (1L, s)
  in
  if s = "none" then Some 0.
  else if digits = "" || not (String.for_all (fun c -> c >= '0' && c <= '9') digits) then None
  else
    let limit = Int64.div 0x3fffffffffffffffL unit_ in
    let add v c =
      let d = Int64.of_int (Char.code c - 48) in
      Option.bind v (fun v ->
          if v > Int64.div (Int64.sub limit d) 10L then None else Some (Int64.add (Int64.mul v 10L) d))
    in
    match Option.map (Int64.mul unit_) (String.fold_left add (Some 0L) digits) with
    | Some v when v >= least -> Some (Int64.to_float v)
    | _ -> None

let invalid_size what v =
  Printf.sprintf
    "invalid value for %s: %s (write a whole number of at least 1K with the unit K, M or G, such as 512M, or `none` for \
     no limit)"
    what (Diag.escape v)

let memory_from_env () =
  match Sys.getenv_opt "RANA_MAX_MEMORY" with
  | None -> default_max_memory
  | Some s -> (
    match parse_size s with
    | Some n -> n
    | None -> cli_error ~head:"syntax error" "E0802" (invalid_size "RANA_MAX_MEMORY" s))

let warn code msg = errln (Diag.render Warning code msg None [])

let folder dir =
  let old = Platform.old_source_files dir in
  if old <> [] then warn "W0017" (Driver.old_extension_msg dir old);
  Platform.source_files dir

(* the sources, and the folder that the paths in them start from *)
let sources_of ?(usage = usage) target =
  let files, base =
    match target with
    | None -> (folder ".", ".")
    | Some f when Platform.is_dir f -> (folder f, f)
    | Some f ->
      if Filename.check_suffix f ".rncl" then
        warn "W0018"
          (Printf.sprintf
             "`%s`: sources end with `.rana` since Rana 0.15 (rename the file); it is read because it is named" f);
      ([ f ], Platform.dir_of f)
  in
  if files = [] then cli_error ~usage "E0804" "no .rana files to load";
  match read files with
  | sources -> (sources, base)
  | exception Diag.Error e -> errln (Diag.render_err e); exit 2

let command args =
  let mode, rest =
    match args with
    | "run" :: r -> (Driver.Run, r)
    | "check" :: r -> (Check, r)
    | "test" :: r -> (Test, r)
    | r -> (Run, r)
  in
  (* options for rana itself, before FILE and -e *)
  let rec options memory = function
    | ("-h" | "--help") :: _ -> outln usage; exit 0
    | "--max-memory" :: v :: r -> (
      match parse_size v with
      | Some n -> options (Some n) r
      | None -> cli_error "E0802" (invalid_size "--max-memory" v))
    | r -> (memory, r)
  in
  let memory, rest = options None rest in
  (* RANA_MAX_MEMORY is read, and so checked, only where the limit applies and no option replaces it *)
  let evaluates = mode <> Check || match rest with "-e" :: _ -> true | _ -> false in
  Rt.max_memory :=
    (match memory with Some n -> n | None -> if evaluates then memory_from_env () else default_max_memory);
  let run_target target args =
    let sources, base = sources_of target in
    Rt.args := args;
    finish (fun () -> run mode sources base)
  in
  match rest with
  | "-e" :: src :: args ->
    (* one input of the REPL; it is evaluated with `check` too *)
    Rt.args := args;
    let src = Cp.decode_lossy src in
    finish (fun () ->
        if mode = Test then run Test [ ("<repl>", Repl.test_source src) ] "."
        else try Repl.eval (Repl.session ~once:true) src with Repl.Quit -> 0)
  | "--" :: args -> run_target None args
  | [] -> run_target None []
  | f :: _ when f <> "-" && String.starts_with ~prefix:"-" f ->
    cli_error ~usage "E0801" ("unknown option: " ^ f)
  | f :: args -> run_target (Some f) args

let stack_limit mib = Gc.set { (Gc.get ()) with stack_limit = mib * 1024 * 1024 / (Sys.word_size / 8) }

(* rana fmt: rewrite the files, or format standard input to standard output. --check prints the names of the files that
   need formatting and ends with 1. Sources with syntax errors are not formatted (2) *)
let fmt args =
  let checks, files = List.partition (( = ) "--check") args in
  let check = checks <> [] in
  (* a source nested more deeply than `rana check` can take in any reasonable time (over 10,000 brackets) is E0601 *)
  stack_limit 8;
  unknown_option "usage: rana fmt [--check] [FILE...]" files;
  let format name text =
    match Driver.parse (Source.make name text) with
    | _ -> Fmt.format text
    | exception Stack_overflow -> Diag.fail Diag.Syntax "E0601" Driver.nesting_limit None
  in
  let changed = ref false in
  let one name text write =
    let out = format name text in
    if not check then write out
    else if out <> text then begin changed := true; outln name end
  in
  try
    if files = [] then one "<stdin>" (Driver.decode "<stdin>" (In_channel.input_all stdin)) print
    else
      List.iter
        (fun f ->
          let text = snd (List.hd (read [ f ])) in
          one f text (fun out ->
              if out <> text then
                try Out_channel.with_open_bin f (fun c -> output_string c out)
                with Sys_error m -> raise (Rt.Output_failed (f, m))))
        files;
    exit (if !changed then 1 else 0)
  with Diag.Error e -> errln (Diag.render_err e); exit 2

let doc args =
  let options, files = List.partition (fun a -> a = "--prelude" || a = "--with-private") args in
  unknown_option "usage: rana doc [--prelude] [--with-private] [FILE...]" files;
  let with_private = List.mem "--with-private" options in
  try
    print
      (if List.mem "--prelude" options then Doc.prelude ~with_private
       else
         let files, base = match files with [] -> (folder ".", ".") | f :: _ -> (files, Platform.dir_of f) in
         Doc.sources ~with_private (read files) base)
  with Diag.Error e -> errln (Diag.render_err e); exit 2

(* set by the native program: a server needs sockets and processes *)
let serve : (string list -> unit) ref =
  ref (fun _ -> cli_error ~usage "E0801" "this version of Rana has no `serve`: it needs the native one")

let bundle : (string list -> unit) ref =
  ref (fun _ -> cli_error ~usage "E0801" "this version of Rana has no `bundle`: it needs the native one")

let main () =
  set_io ();
  Driver.phases := Sys.getenv_opt "RANA_PHASES" <> None;
  Driver.phase "start";
  Machine.count_live := Sys.getenv_opt "RANA_COUNT_LIVE" <> None || (Sys.backend_type <> Native && !Rt.host_heap = None);
  (* Built-ins that evaluate their arguments (Text.join, inspect, ...) use the host stack, as do the parser and the
     checker. 64 MiB is also what the tests of the Scala implementation run with; the default, 1 GiB, is reached very
     slowly since every minor collection scans the stack *)
  stack_limit 64;
  try
    match List.tl (Array.to_list Sys.argv) with
    | [ "--version" ] -> outln (Printf.sprintf "rana %s (%s)" Driver.version Driver.language_label)
    | "cases" :: dir :: r ->
      Rt.max_memory := memory_from_env ();
      Case_runner.main dir (match r with p :: _ -> p | [] -> "")
    | "fmt" :: args -> fmt args
    | "doc" :: args -> doc args
    | "fmt-cases" :: files -> Fmt_cases.main files
    | "repl" :: _ ->
      Rt.max_memory := memory_from_env ();
      Repl.interactive ()
    | "lsp" :: args -> exit (Lsp.main ~write:print args)
    | "serve" :: args -> !serve args
    | "bundle" :: args -> !bundle args
    | args -> command args
  with Rt.Output_failed (stream, m) ->
    (* the reader of a pipe may leave; that is not worth a message *)
    if Text_fns.find "broken pipe" (String.lowercase_ascii m) 0 < 0 then begin
      try prerr_endline (Diag.render Run "R0017" (Printf.sprintf "cannot write to %s: %s" stream m) None [])
      with Sys_error _ -> ()
    end;
    exit 3
