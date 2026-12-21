(* Command-line tests (D49 exit codes, the program folder, Io.args; D50 #! lines; A14-5 files to read and the entry).
   dune runs in the tests folder. rana is ../bin/rana.exe *)
let rana = Filename.concat (Sys.getcwd ()) "../bin/rana.exe"
let fails = ref 0
let total = ref 0
let read f = In_channel.with_open_bin f In_channel.input_all
let tmp = Filename.get_temp_dir_name ()

(* run cmd with sh and return (exit code, standard output) *)
let sh cmd =
  let out = Filename.temp_file "rana_cli" ".out" in
  let code = Sys.command (Printf.sprintf "%s > %s 2>/dev/null" cmd (Filename.quote out)) in
  let s = read out in
  Sys.remove out;
  (code, String.trim s)

let check name cmd want_code want_out =
  incr total;
  let code, out = sh cmd in
  let ok = code = want_code && (want_out = None || Some out = want_out) in
  if not ok then incr fails;
  Printf.printf "%s %s (exit code %d, output %s)\n" (if ok then "ok  " else "FAIL") name code out

(* also check that standard error contains want_err *)
let check_err name cmd want_code want_out want_err =
  incr total;
  let errf = Filename.temp_file "rana_cli" ".err" in
  let outf = Filename.temp_file "rana_cli" ".out" in
  let code = Sys.command (Printf.sprintf "%s > %s 2>%s" cmd (Filename.quote outf) (Filename.quote errf)) in
  let out = String.trim (read outf) in
  Sys.remove outf;
  let err = read errf in
  Sys.remove errf;
  let has s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0 in
  let ok = code = want_code && out = want_out && has err want_err in
  if not ok then incr fails;
  Printf.printf "%s %s (exit code %d, output %s, stderr %s)\n" (if ok then "ok  " else "FAIL") name code out (String.trim err)

let src s = Filename.quote s
let r args = Printf.sprintf "%s %s" (Filename.quote rana) args

(* a source of several lines *)
let lines l = String.concat "\n" l

(* a program with the entry Main.main (rana run needs an entry; A14-5) *)
let prog body = "project {\n  entry: Main.main,\n},\n" ^ body

(* a temporary file with the given source (rana test and rana check of a file; -e is one REPL input for every subcommand, N101) *)
let file s =
  let f = Filename.temp_file "rana_cli" ".rana" in
  Out_channel.with_open_bin f (fun oc -> output_string oc s);
  Filename.quote f

(* S5: everything printed (standard output and error) contains want and no control character other than line feed and tab *)
let check_safe name cmd want_code want =
  incr total;
  let outf = Filename.temp_file "rana_cli" ".out" in
  let code = Sys.command (Printf.sprintf "%s > %s 2>&1" cmd (Filename.quote outf)) in
  let out = read outf in
  Sys.remove outf;
  let has s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0 in
  let raw = String.exists (fun c -> (Char.code c < 0x20 && c <> '\n' && c <> '\t') || Char.code c = 0x7F) out in
  let ok = code = want_code && has out want && not raw in
  if not ok then incr fails;
  Printf.printf "%s %s (exit code %d, output %s)\n" (if ok then "ok  " else "FAIL") name code (String.escaped (String.trim out))

(* passes the check (A35: a constructor application) but needs its own result when evaluated *)
let loop_expr = "{ xs: Cons (+ 1 (List.sum xs)) Nil, xs, }"
let repl_cmd inputs = Printf.sprintf "printf '%%s\\n' %s | %s repl 2>&1 | tail -n +2" (String.concat " " (List.map Filename.quote inputs)) (Filename.quote rana)

let () =
  (* exit codes: 0 for success, 2 for errors of the check stage, 3 for runtime failures, n for Io.exit n (1 outside 0-255) *)
  check "--version" (r "--version") 0 (Some "rana {VERSION} (Ranuncula {LANGUAGE_VERSION} Beta)");
  (* -e is one REPL input for every subcommand (N92, N101): an expression is evaluated and shown, bindings are defined; no entry is needed *)
  check "normal exit" (r ("-e " ^ src "+ 1 2")) 0 (Some "3");
  check "syntax error is 2" (r ("-e " ^ src "(1")) 2 None;
  check "type error is 2" (r ("-e " ^ src "+ 1 \"a\"")) 2 None;
  check "missing case arm is 2" (r ("-e " ^ src "case (Some 1)\n  | None -> 0")) 2 None;
  check "A35: a value that is not a function and refers to itself is 2" (r ("-e " ^ src "x: + x 1")) 2 None;
  check "runtime failure (value needing its own result) is 3" (r ("-e " ^ src loop_expr)) 3 None;
  check "out of memory is 3" (r ("--max-memory 64M -e " ^ src "length (reverse (List.range 1 100000000))")) 3 None;
  check "Io.exit 5 is 5" (r ("-e " ^ src "Io.exit 5")) 5 None;
  (* A78-1 (0.15): a Fail left at the entry writes failed: and its inspect form on standard error; the exit code is 1 *)
  check_err "A78: a Fail left at the entry is 1" (r ("run " ^ file (prog "main: do {\n  Io.println \"x\",\n  s <- Io.read-file \"no-such-file-a78.txt\",\n  Io.println s,\n},"))) 1 "x" "failed: FileNotFound \"no-such-file-a78.txt\"";
  check "Io.exit 300 is 1" (r ("-e " ^ src "Io.exit 300")) 1 None;
  check "bindings with -e are defined" (r ("-e " ^ src "x: 20,\ny: 1,")) 0 (Some ";; x y");
  check "bindings and a namespace in one -e" (r ("-e " ^ src "x: 20,\nA: {\n  y: 1,\n},")) 0 (Some ";; A x");
  check "an expression with a block" (r ("-e " ^ src "{ x: 20, + x 1, }")) 0 (Some "21");
  check "an Io expression runs" (r ("-e " ^ src "Io.println \"hi\"")) 0 (Some "hi");
  check "REPL: loose bindings" (repl_cmd [ "x: 20"; "y: 1"; "+ x y" ]) 0 (Some "rana> ;; x\nrana> ;; y\nrana> 21\nrana>");
  (* A14-5: rana run needs an entry; rana check and rana test do not *)
  check_err "A14-5: rana run without an entry is an error" (r "run cli/prog/lib.rana") 2 "" "[E0457]";
  check "A14-5: rana check works without an entry" (r ("check " ^ file "main: 1,")) 0 (Some "Main.main: Num");
  (* a folder: the direct .rana files except those starting with `_` *)
  check "folder: the direct .rana files are read (not `_` files, not subfolders)" (r "cli/prog") 0 (Some "42");
  check "folder: rana check works" (r "check cli/prog | grep Lib.x") 0 (Some "Lib.x: Num");
  check_err "folder: rana run without project { } is an error" (r "run cli/prog/lib.rana") 2 "" "[E0457]";
  check "folder: rana check of a file without project { }" (r "check cli/prog/lib.rana") 0 (Some "Lib.x: Num");
  (* A60: libs *)
  check "libs: the folders are read from the folder of the file with project { }" (r "cli/libs/app/main.rana") 0 (Some "Geo.Point 3 4\n25\n\"a\"");
  check "libs: started from another folder" ("cd cli/libs/app && " ^ r "main.rana") 0 (Some "Geo.Point 3 4\n25\n\"a\"");
  check "libs: a program folder" (r "cli/libs/app") 0 (Some "Geo.Point 3 4\n25\n\"a\"");
  check "libs: `_` files and subfolders of a library are not read" (r "check cli/libs/app/main.rana | grep -c -E 'Hidden|Sub'") 1 (Some "0");
  check "libs: rana check shows the names of the libraries" (r "check cli/libs/app/main.rana | grep Geo.dist2") 0 (Some "Geo.dist2: Geo.Point -> Num");
  check "libs: rana doc documents the libraries" (r "doc cli/libs/app/main.rana") 0 (Some (String.trim (read "cli/libs/app.md")));
  check_err "libs: a namespace of a library bound by the program" (r "cli/libs/clash/main.rana") 2 "" "[E0621]";
  check_err "libs: a namespace bound by two libraries" (r "cli/libs/twice/main.rana") 2 "" "[E0622]";
  check_err "libs: a library with bindings of Main" (r "cli/libs/onefile/main.rana") 2 "" "[E0620]";
  check_err "libs: a library with project { } (the libs of a library are not read)" (r "cli/libs/uses-withproj/main.rana") 2 "" "[E0620]";
  check_err "libs: a folder that does not exist" (r "cli/libs/missing/main.rana") 2 "" "main.rana:1:36: syntax error [E0618]";
  check_err "libs: not a list" (r "cli/libs/notlist/main.rana") 2 "" "[E0617]";
  check_err "libs: a folder written twice" (r "cli/libs/same/main.rana") 2 "" "[E0619]";
  check_err "libs: the same folder written in another way (N131)" (r "cli/libs/same2/main.rana") 2 "" "[E0619]";
  check_err "libs: the same folder through `..` (N131)" (r "cli/libs/same3/main.rana") 2 "" "[E0619]";
  check_err "libs: the same folder through a symbolic link (N131)"
    ("(ln -sfn json cli/libs/jsonlink && " ^ r "cli/libs/symlink/main.rana" ^ "; s=$?; rm -f cli/libs/jsonlink; exit $s)")
    2 "" "[E0619]";
  check_err "libs: an alias directly in a library file (N132)" (r "cli/libs/withalias/main.rana") 2 "" "[E0623]";
  check_err "libs: a list value of another item" (r ("check " ^ file "project { entry: Main.main, spec: [\"0.9\"], },\nmain: 1,\n")) 2 "" "[E0610]";
  (* exit codes of rana test (D57): 0 if all succeed (including no tests), 1 on failure, 2 for check errors, 3 for a runtime failure during evaluation *)
  check "test: all succeed is 0" (r ("test " ^ file "t: Test.eq \"a\" 1 1,")) 0 None;
  check "test: no tests is 0" (r ("test " ^ file "main: 0,")) 0 None;
  check "test: a failed test is 1" (r ("test " ^ file "t: Test.eq \"b\" 1 2,\nu: Test.eq \"a\" 1 1,")) 1 None;
  check "test: check error is 2" (r ("test " ^ file "t: Test.eq \"c\" 1 \"a\",")) 2 None;
  let loop_test extra = lines ([ "xs: Cons (+ 1 (List.sum xs)) Nil,"; "t: Test.eq \"d\" xs [1]," ] @ extra) in
  check "test: runtime failure during evaluation is 3" (r ("test " ^ file (loop_test []))) 3 None;
  check "test: both a failure and a runtime failure is 3" (r ("test " ^ file (loop_test [ "a: Test.eq \"b\" 1 2," ]))) 3 None;
  (* N68: the remaining tests are still evaluated and reported after a runtime failure *)
  check "N68: tests after a runtime failure are evaluated" (r ("test " ^ file (loop_test [ "u: Test.eq \"a\" 1 1," ])) ^ " | grep -c '^ok   Main.u'") 0 (Some "1");
  (* N67: if the name of the current folder is not valid UTF-8, Io.current-dir turns the invalid bytes into U+FFFD *)
  let bad = Filename.concat tmp (Printf.sprintf "rana_cli_x\xff_%d" (Unix.getpid ())) in
  (try Unix.mkdir bad 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  check "N67: invalid bytes of Io.current-dir become U+FFFD"
    (Printf.sprintf "cd %s && %s -e %s | sed 's|.*/||'" (Filename.quote bad) (Filename.quote rana) (src "do {\n  d <- Io.current-dir,\n  Io.println d,\n}"))
    0
    (Some (Printf.sprintf "rana_cli_x\xef\xbf\xbd_%d" (Unix.getpid ())));
  Unix.rmdir bad;
  (* rana fmt (tool): --check gives 1 if formatting is needed, 0 if not, 2 for syntax errors. Standard input to standard output *)
  check "fmt: --check is 0 when already formatted" (r "fmt --check fmt/basic.expected") 0 None;
  check "fmt: --check is 1 when formatting is needed" (r "fmt --check fmt/basic.rana") 1 (Some "fmt/basic.rana");
  check "fmt: syntax error is 2" ("echo 'main: (1' | " ^ r "fmt") 2 None;
  check "fmt: formats standard input" ("printf 'main : [1\\n2],\\n' | " ^ r "fmt") 0 (Some "main: [1\n       2],");
  check_err "fmt: --no-break is an unknown option" ("echo 'main: 1' | " ^ r "fmt --no-break") 2 "" "error [E0801]: unknown option: --no-break";
  (* D65: texts are English only. RANA_LANG is ignored and --lang is an unknown option *)
  let bad = src "nothing" in
  check_err "D65: texts are English" (r ("-e " ^ bad)) 2 "" "type error [E0447]: the name `nothing` is not defined";
  check_err "D65: RANA_LANG is ignored" ("RANA_LANG=ja " ^ r ("-e " ^ bad)) 2 "" "type error [E0447]: the name `nothing` is not defined";
  check_err "D65: --lang is an unknown option" (r ("--lang ja -e " ^ bad)) 2 "" "error [E0801]: unknown option: --lang";
  check_err "D65: runtime failure" (r ("-e " ^ src loop_expr)) 3 "" "runtime error [R0004]";
  check_err "D65: syntax error in fmt" ("echo 'main: (1' | " ^ r "fmt") 2 "" "syntax error [E0";
  (* N106: rana test -e runs the Test bindings defined in the input *)
  check "N106: test -e runs the tests of the input" (r ("test -e " ^ src "t: Test.eq \"a\" 1 1,")) 0 (Some "ok   Main.t\n;; tests: 1, passed: 1");
  check "N106: test -e with a failed test is 1" (r ("test -e " ^ src "t: Test.eq \"a\" 1 1, u: Test.eq \"b\" 1 2,")) 1
    (Some "ok   Main.t\nFAIL Main.u: b: actual 1, expected 2\n;; tests: 2, passed: 1");
  (* N111: an expression is not evaluated (W0016); without Test bindings the result is tests: 0 and exit code 0 *)
  check_err "N111: test -e with an expression does not evaluate it" (r ("test -e " ^ src "Io.println \"hi\"")) 0 ";; tests: 0, passed: 0"
    "<repl>:1:1: warning [W0016]";
  check_err "N111: test -e leaves out the expression and runs the tests" (r ("test -e " ^ src "+ 1 2, t: Test.eq \"a\" 1 1,")) 0
    "ok   Main.t\n;; tests: 1, passed: 1" "<repl>:1:1: warning [W0016]";
  check "N111: test -e with definitions only" (r ("test -e " ^ src "f: \\x. x,")) 0 (Some ";; tests: 0, passed: 0");
  check "N111: test -e with a syntax error is 2" (r ("test -e " ^ src "{ a: 1, a }")) 2 None;
  (* S5: control characters from the program are escaped in diagnostics and test reports *)
  let esc = "\027[2J" in
  check_safe "S5: source line with a raw escape" (r ("check " ^ file ("y: zz, ; " ^ esc ^ "\n"))) 2 "; \\u{1B}[2J";
  check_safe "S5: deprecated explanation" (r ("check " ^ file ("A: { f: 1 deprecated \"old" ^ esc ^ "\", },\nx: A.f,\n"))) 0 "A.f is deprecated. old\\u{1B}[2J";
  check_safe "S5: FAIL line" (r ("test " ^ file ("t: Test.eq \"a" ^ esc ^ "\" 1 2,\n"))) 1 "FAIL Main.t: a\\u{1B}[2J: actual 1, expected 2";
  check_safe "S5: error text of a regular expression" (r ("check " ^ file "x: #re(\"(\\u{1B}[31m\"),\n")) 2 "(\\u{1B}[31m";
  check_safe "S5: string value in a runtime failure" (r ("-e " ^ src "Text.to-num \"\\u{1B}\" |> get-or 0")) 0 "0";
  check_safe "S5: C1 control (U+009B)" (r ("check " ^ file ("y: zz, ; \xc2\x9b2J\n"))) 2 "; \\u{9B}2J";
  (* S2, D2, A3: input of the REPL and -e *)
  check "S2: a line of only spaces does nothing, an earlier input is not run again" (repl_cmd [ "+ 1 2"; "   "; "  |> inspect" ]) 0 None;
  check "D2: a parenthesis in a string in an interpolation" (repl_cmd [ "length \"\\(\"(\")\""; "+ 1 2" ]) 0 (Some "rana> 1\nrana> 3\nrana>");
  check "S2: an open bracket continues" (repl_cmd [ "(+ 1"; " 2)"; "\"a"; "b\"" ]) 0 (Some "rana> ....> 3\nrana> ....> \"a\\nb\"\nrana>");
  check_err "A3: the input cannot close the wrapping" (r ("-e " ^ src "1), x: (2")) 2 "" "<repl>:1:2: syntax error [E0809]: this `)` closes no bracket";
  check_err "A3: an open bracket in -e" (r ("-e " ^ src "[1 2")) 2 "" "<repl>:1:1: syntax error [E0808]";
  check_err "A3: a missing value points at the end of the input" (r ("-e " ^ src "f: \\x.")) 2 "" "<repl>:1:7: syntax error [E0262]";
  check_err "A3: a type error points into the input" (r ("-e " ^ src "+ 1 \"a\"")) 2 "" "<repl>:1:5: type error [E0403]";
  check_err "A3: an entry error points at the input" (r ("-e " ^ src "map")) 2 "" "<repl>:1:1: type error [E0459]";
  check_err "A3: definitions and expressions mixed" (r ("-e " ^ src "x: 1, + x 1")) 2 "" "<repl>:1:7: syntax error [E0806]";
  check "N121: the S4 hint in the REPL is a note of E0296"
    (repl_cmd [ "type Rect: | Rect Num Num"; "r: Rect 1 1" ]) 0
    (Some "rana> ;; Rect\nrana> <repl>:1:9: syntax error [E0296]: `r: Rect ...` is read as a type annotation, because its right side starts with the type name `Rect`, and a type cannot contain what follows\n  r: Rect 1 1\n          ^\n<repl>:1:1: note: `r: Rect 1 1` is read as a type annotation, because its right side starts with a type name; if it is meant as a value, wrap the right side in parentheses: `r: (Rect 1 1)`\n  r: Rect 1 1\n  ^\nrana>");
  check "A3: a comment at the end of -e" (r ("-e " ^ src "+ 1 2 ; three")) 0 (Some "3");
  (* S6: --max-memory takes a positive decimal integer with an optional K, M or G *)
  List.iter
    (fun v -> check_err ("S6: --max-memory " ^ v ^ " is E0802") (r ("--max-memory " ^ src v ^ " -e 1")) 2 "" ("error [E0802]: invalid value for --max-memory: " ^ v))
    [ "0"; "1023"; "-5"; "0x100"; "1g"; "2KB"; "1_000K"; "99999999999999999999"; "8589934591G"; " 1G"; "" ];
  List.iter (fun v -> check ("S6: --max-memory " ^ v) (r ("--max-memory " ^ v ^ " -e 1")) 0 (Some "1")) [ "1024"; "1K"; "64M"; "2G" ];
  (* N118: `none` means no limit; RANA_MAX_MEMORY has the same form and an invalid value is E0802, not ignored *)
  List.iter (fun v -> check ("N118: --max-memory " ^ v) (r ("--max-memory " ^ v ^ " -e 1")) 0 (Some "1")) [ "none" ];
  List.iter
    (fun v -> check_err ("N118: --max-memory " ^ v ^ " is E0802") (r ("--max-memory " ^ src v ^ " -e 1")) 2 "" ("error [E0802]: invalid value for --max-memory: " ^ v))
    [ "None"; "NONE"; "0K"; "64m"; "1k" ];
  List.iter
    (fun v -> check_err ("N118: RANA_MAX_MEMORY=" ^ v ^ " is E0802") (Printf.sprintf "RANA_MAX_MEMORY=%s %s" (src v) (r "-e 1")) 2 "" ("error [E0802]: invalid value for RANA_MAX_MEMORY: " ^ v))
    [ "abc"; "0"; "64m"; "-1G"; "" ];
  List.iter (fun v -> check ("N118: RANA_MAX_MEMORY=" ^ v) (Printf.sprintf "RANA_MAX_MEMORY=%s %s" v (r "-e 1")) 0 (Some "1")) [ "none"; "64M" ];
  (* N123: RANA_MAX_MEMORY is checked only by the subcommands that evaluate (run, test, repl, -e); rana check of files
     does not evaluate and uses no limit, so it ignores it, as fmt, lsp and doc do. N124: --max-memory overrides it unchecked *)
  let ok_src = file "x: 1,\n" in
  let bad = "RANA_MAX_MEMORY=bad " in
  check "N123: check of a file ignores RANA_MAX_MEMORY" (bad ^ r ("check " ^ ok_src)) 0 (Some "Main.x: Num");
  check "N123: fmt ignores RANA_MAX_MEMORY" (bad ^ r ("fmt --check " ^ ok_src)) 0 None;
  check "N123: doc ignores RANA_MAX_MEMORY" (bad ^ r ("doc " ^ ok_src)) 0 None;
  check "N123: lsp ignores RANA_MAX_MEMORY"
    (Printf.sprintf "printf 'Content-Length: 44\\r\\n\\r\\n%s' | %s%s" {|{"jsonrpc":"2.0","id":1,"method":"shutdown"}|} bad (r "lsp")) 0
    (Some "Content-Length: 38\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}");
  List.iter
    (fun (name, cmd) -> check_err ("N123: " ^ name ^ " checks RANA_MAX_MEMORY") (bad ^ cmd) 2 "" "error [E0802]: invalid value for RANA_MAX_MEMORY: bad")
    [ ("run", r ("run " ^ ok_src)); ("test", r ("test " ^ ok_src)); ("check -e", r "check -e 1"); ("test -e", r "test -e 1"); ("repl", "echo :quit | " ^ bad ^ r "repl") ];
  check "N124: --max-memory overrides an invalid RANA_MAX_MEMORY unchecked" (bad ^ r "--max-memory 1G -e 1") 0 (Some "1");
  check "N124: --max-memory none with an invalid RANA_MAX_MEMORY" (bad ^ r ("run --max-memory none " ^ file "project { entry: Main.main, },\nmain: 2,\n")) 0 (Some "2");
  check_err "N118: the limit of RANA_MAX_MEMORY applies" (Printf.sprintf "RANA_MAX_MEMORY=64M %s" (r ("-e " ^ src "Text.repeat 100000000 \"abcdefgh\" |> length"))) 3 "" "R0001";
  check "N118: --max-memory none lifts the limit of RANA_MAX_MEMORY" (Printf.sprintf "RANA_MAX_MEMORY=64M %s" (r ("--max-memory none -e " ^ src "Text.repeat 10000000 \"abcdefgh\" |> length"))) 0 (Some "80000000");
  (* N119: inspect round trip: pasting the result of inspect as source gives the same value *)
  let lit =
    "\"" ^ String.concat "" (List.map (Printf.sprintf "\\u{%X}") (List.init 32 Fun.id @ [ 0x7F ] @ List.init 32 (fun i -> 0x80 + i)))
    ^ " \\\" \\\\ \\\\( { } \\u{A0} \\u{200B} \\u{1F600} \\n\\t\\r end\""
  in
  List.iter
    (fun (name, v) ->
      let _, printed = sh (r ("-e " ^ src ("Io.println (inspect (" ^ v ^ "))"))) in
      check ("N119: inspect round trip of " ^ name) (r ("-e " ^ src ("= (" ^ printed ^ ") (" ^ v ^ ")"))) 0 (Some "True"))
    [ ("a text with every control character", lit); ("a list", "[" ^ lit ^ " \"b\"]"); ("Some", "Some " ^ lit); ("Pair", "Pair " ^ lit ^ " 1") ];
  check "D65: failure reason of test" (r ("test " ^ file "t: Test.eq \"a\" 1 2,")) 1 (Some "FAIL Main.t: a: actual 1, expected 2\n;; tests: 1, passed: 0");
  (* rana repl (tool): remembering definitions, multi-line input, continuation lines, :type, running Io *)
  check "repl: Num and Bytes" (repl_cmd [ "/ 1 3"; "0.5f"; "Bytes.of [1 2]"; ":type Bytes.of []"; "Debug.trace \"t\" 1" ]) 0
    (Some "rana> 1/3\nrana> 0.5f\nrana> Bytes.of [1 2]\nrana> Bytes\nrana> t\n1\nrana>");
  check "repl"
    (repl_cmd [ "f: \\(n Num). ("; "  + n 1"; ")"; "f 41"; ":type f"; "[1 (f 2)"; " 3]"; "Io.println \"hi\""; "f: \\(n Num). * n 10"; "f 4"; "g 1"; "Io.exit 3" ])
    0
    (Some
       "rana> ....> ....> ;; f\nrana> 42\nrana> Num -> Num\nrana> ....> [1 3 3]\nrana> hi\nrana> ;; f\nrana> 40\nrana> <repl>:1:1: type error [E0447]: the name `g` is not defined\n  g 1\n  ^\nrana> [exit 3]\nrana>");
  (* S2: an indented line is a new input; only an open bracket, string or interpolation continues an input *)
  (* A78 (N159, 0.15.1): the interactive REPL shows a Fail left in an input and waits for the next one *)
  check "repl: a Fail left in an input is shown and the REPL goes on" (repl_cmd [ "Fail.fail InvalidNumber"; "+ 1 2" ]) 0
    (Some "rana> failed: InvalidNumber\nrana> 3\nrana>");
  check "repl: an indented line does not continue the previous input" (repl_cmd [ "type Color: | Red | Green"; "  derive inspect"; "[1 2 3]"; "  |> List.sum" ]) 0
    (Some "rana> ;; Color Green Red\nrana> <repl>:1:3: syntax error [E0262]: expected an expression, but found `derive`\n    derive inspect\n    ^\nrana> [1 2 3]\nrana> <repl>:1:3: type error [E0459]: type variables remain in the entry `Main.repl-input`, so implementations cannot be selected (required: List.sum: List _a -> _a)\n    |> List.sum\n    ^\nrana>");
  (* rana doc (tool): prints ;;; docs, names and types as Markdown. Also for the prelude *)
  check "doc" (r "doc cli/doc/geo.rana") 0 (Some (String.trim (read "cli/doc/geo.md")));
  check "doc --prelude" (r "doc --prelude | grep -c '^### '") 0 None;
  check "doc --prelude types" (r "doc --prelude | grep -A3 '^### `then`' | tail -1") 0 (Some "then: (a -> _m b) -> _m a -> _m b");
  (* Io.args: everything after the file becomes the program's arguments in order. Options for rana and the file name are not included *)
  check "Io.args is what follows the file" (r "run --max-memory 1G cli/args.rana a \"b c\" --x -- --max-memory") 0
    (Some "[\"a\" \"b c\" \"--x\" \"--\" \"--max-memory\"]");
  check "Io.args (no arguments)" (r "cli/args.rana") 0 (Some "[]");
  check "Io.args (-e)" (r ("-e " ^ src "do {\n  a <- Io.args,\n  Io.println (inspect a),\n}" ^ " 1 2")) 0 (Some "[\"1\" \"2\"]");
  (* the program folder: extern paths are relative to the given file's folder; Io.read-file is relative to the current folder *)
  check "extern relative to the file's folder, Io.read-file relative to the current folder" (r "run cli/sub/ext.rana") 0
    (Some "[\"a\" \"Ok \\\"hello\\\"\"]");
  check "started from another folder" ("cd cli && " ^ r "run sub/ext.rana") 0 (Some "[\"a\" \"Err (FileNotFound \\\"cli/data.txt\\\")\"]");
  (* #! lines: run directly as an executable file (with rana on PATH) *)
  let bin = Filename.concat tmp (Printf.sprintf "rana_cli_bin_%d" (Unix.getpid ())) in
  (try Unix.mkdir bin 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let link = Filename.concat bin "rana" in
  (try Sys.remove link with Sys_error _ -> ());
  Unix.symlink rana link;
  let script = Filename.concat bin "shebang.rana" in
  Out_channel.with_open_bin script (fun oc -> output_string oc (read "cli/shebang.rana"));
  Unix.chmod script 0o755;
  check "run a file with a #! line directly" (Printf.sprintf "PATH=%s:$PATH %s x y" (Filename.quote bin) (Filename.quote script)) 0 (Some "shebang\n[\"x\" \"y\"]");
  check "run a file with a #! line with rana run" (r "run cli/shebang.rana") 0 (Some "shebang\n[]");
  check "#! not at the start is a syntax error" (r ("check -e " ^ file (prog "\n#!x\nmain: 1,"))) 2 None;
  Sys.remove script;
  Sys.remove link;
  Unix.rmdir bin;
  (* docs/tutorial.md: every program (a code block starting with `project {`) runs, and prints the output block right after it *)
  let blocks =
    let lines = String.split_on_char '\n' (read "../docs/tutorial.md") in
    let rec go acc cur = function
      | [] -> List.rev acc
      | l :: rest when String.length l >= 3 && String.sub l 0 3 = "```" -> (
          match cur with
          | None -> go acc (Some (String.sub l 3 (String.length l - 3), [])) rest
          | Some (lang, ls) -> go ((lang, String.concat "\n" (List.rev ls)) :: acc) None rest)
      | l :: rest -> go acc (match cur with Some (lang, ls) -> Some (lang, l :: ls) | None -> None) rest
    in
    go [] None lines
  in
  let starts_with p s = String.length s >= String.length p && String.sub s 0 (String.length p) = p in
  let rec programs k = function
    | ("", prog) :: rest when starts_with "project {" prog ->
        let want = match rest with ("", out) :: _ when not (starts_with "project {" out) -> Some (String.trim out) | _ -> None in
        let f = Filename.concat tmp (Printf.sprintf "rana_tutorial_%d_%d.rana" (Unix.getpid ()) k) in
        Out_channel.with_open_bin f (fun oc -> output_string oc prog);
        check (Printf.sprintf "tutorial program %d" k) (r (src f ^ " </dev/null")) 0 want;
        Sys.remove f;
        programs (k + 1) rest
    | _ :: rest -> programs k rest
    | [] -> ()
  in
  programs 1 blocks;
  Printf.printf "%d/%d passed\n" (!total - !fails) !total;
  if !fails > 0 then exit 1
