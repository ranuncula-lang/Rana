(* Reproducers of the adversarial-testing report fixed in 0.7 (B1-B4, C1, C3-C7), run against the rana command.
   Resource items check the exit code and a time bound; speed items also check how the time grows when the input
   grows four times (linear work grows about 4 times, quadratic work about 16 times).
   dune runs in the tests folder. rana is ../bin/rana.exe *)
let rana = Filename.concat (Sys.getcwd ()) "../bin/rana.exe"
let fails = ref 0
let total = ref 0
let q = Filename.quote
let read f = In_channel.with_open_bin f In_channel.input_all
let has s sub = let n = String.length sub in let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in go 0

let count s sub =
  let n = String.length sub in
  let rec go i k = if i + n > String.length s then k else if String.sub s i n = sub then go (i + n) (k + 1) else go (i + 1) k in
  go 0 0

let made = ref []

let temp ext content =
  let f = Filename.temp_file "rana_adv" ext in
  made := f :: !made;
  Out_channel.with_open_bin f (fun oc -> output_string oc content);
  f

let report name ok detail =
  incr total;
  if not ok then incr fails;
  Printf.printf "%s %s (%s)\n%!" (if ok then "ok  " else "FAIL") name detail

(* run a shell command; standard output and error together. Returns exit code, output, seconds *)
let run cmd =
  let out = Filename.temp_file "rana_adv" ".out" in
  let t = Unix.gettimeofday () in
  let code = Sys.command (Printf.sprintf "%s > %s 2>&1" cmd (q out)) in
  let dt = Unix.gettimeofday () -. t in
  let s = read out in
  Sys.remove out;
  (code, s, dt)

let short s = let s = String.trim s in String.escaped (if String.length s > 160 then String.sub s 0 160 ^ "..." else s)

let expect name cmd want_code want limit =
  let code, out, dt = run cmd in
  report name (code = want_code && has out want && dt < limit) (Printf.sprintf "exit code %d, %.2fs, %s" code dt (short out))

(* time of the faster of two runs *)
let timed cmd = let _, _, a = run cmd in let _, _, b = run cmd in Float.min a b

(* growth: the time for 4n must be under ratio times the time for n (or both under the floor, where timing is noise) *)
let growth name ?(ratio = 9.) ?(floor = 0.25) make_cmd n =
  let t1 = timed (make_cmd n) and t4 = timed (make_cmd (4 * n)) in
  report name (t4 < floor || t4 < ratio *. Float.max t1 0.01) (Printf.sprintf "n=%d %.3fs, 4n=%d %.3fs, ratio %.1f" n t1 (4 * n) t4 (t4 /. Float.max t1 0.001))

let r args = Printf.sprintf "%s %s" (q rana) args
let frame body = Printf.sprintf "Content-Length: %d\r\n\r\n%s" (String.length body) body

let () =
  (* B1: a power too large for the number library is a runtime failure (R0001, exit code 3), not a crash *)
  expect "B1: ^ 2 (^ 2 40)" (r ("-e " ^ q "^ 2 (^ 2 40)")) 3 "R0001" 5.;
  expect "B1: ^ 2 (^ 2 36)" (r ("-e " ^ q "^ 2 (^ 2 36)")) 3 "R0001" 5.;
  expect "B1: ^ 1 (^ 2 100) is still computed" (r ("-e " ^ q "^ 1 (^ 2 100)")) 0 "1" 5.;
  (* C1: the size of a result is estimated before memory is taken *)
  expect "C1: Text.repeat beyond --max-memory" (r ("--max-memory 64M -e " ^ q "Text.repeat 100000000 \"abcdefgh\" |> length")) 3 "R0001" 5.;
  expect "C1: a power beyond --max-memory" (r ("--max-memory 64M -e " ^ q "display (^ 3 1000000000) |> length")) 3 "R0001" 5.;
  expect "C1: Text.repeat within --max-memory" (r ("--max-memory 64M -e " ^ q "Text.repeat 1000000 \"ab\" |> length")) 0 "2000000" 5.;
  (* B2: formatting deeply nested input stops with E0601 *)
  let deep = temp ".rncl" ("x: " ^ String.make 100_000 '(' ^ "1" ^ String.make 100_000 ')' ^ ",\n") in
  expect "B2: fmt of 100,000 nested parentheses" (r ("fmt --check " ^ q deep)) 2 "E0601" 20.;
  let deep2 = temp ".rncl" ("x: " ^ String.make 100_000 '[' ^ "1" ^ String.make 100_000 ']' ^ ",\n") in
  expect "B2: fmt of 100,000 nested brackets" (r ("fmt --check " ^ q deep2)) 2 "E0601" 20.;
  Sys.remove deep;
  Sys.remove deep2;
  (* B3: malformed messages get -32700 and the server keeps answering *)
  let msgs =
    String.concat ""
      [
        frame {|{"jsonrpc":"2.0","id":1,"method":"x","params":"\uZZZZ"}|};
        frame (String.make 1_000_000 '[');
        "Content-Length: -5\r\n\r\n";
        "Content-Length: abc\r\n\r\n";
        frame {|{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}|};
        frame {|{"jsonrpc":"2.0","id":3,"method":"shutdown"}|};
        frame {|{"jsonrpc":"2.0","method":"exit"}|};
      ]
  in
  let inp = temp ".in" msgs in
  let code, out, dt = run (r ("lsp < " ^ q inp)) in
  report "B3: LSP answers malformed messages with -32700 and goes on"
    (code = 0 && count out "\"code\":-32700" = 4 && has out "\"id\":2,\"result\"" && has out "\"id\":3")
    (Printf.sprintf "exit code %d, %.2fs, %d errors" code dt (count out "\"code\":-32700"));
  Sys.remove inp;
  (* B4: a wasm extension runs under an address-space limit *)
  expect "B4: extern under ulimit -v 400000"
    (Printf.sprintf "sh -c %s" (q (Printf.sprintf "ulimit -v 400000; %s run cases/s2_extern.rncl" (q rana))))
    0 "\"abc\"" 20.;
  (* C4: types that double at each step are shared, not expanded; printed types are cut off *)
  let chain n =
    let b = Buffer.create 256 in
    Buffer.add_string b "project {\n  entry: Main.main,\n},\nf0: \\x. Pair x x,\n";
    for i = 1 to n do Buffer.add_string b (Printf.sprintf "f%d: \\x. f%d (f%d x),\n" i (i - 1) (i - 1)) done;
    Buffer.add_string b (Printf.sprintf "main: Pair.first (f%d 1) |> \\_. \"ok\",\n" n);
    temp ".rncl" (Buffer.contents b)
  in
  let f5 = chain 5 in
  expect "C4: check of f0..f5" (r ("check " ^ q f5)) 0 "Main.f5: a -> Pair" 5.;
  let code, out, _ = run (r ("check " ^ q f5)) in
  report "C4: the printed type of f5 is cut off" (code = 0 && String.length out < 20_000 && has out "...") (Printf.sprintf "%d bytes" (String.length out));
  expect "C4: run of f0..f5" (r ("run " ^ q f5)) 0 "\"ok\"" 5.;
  Sys.remove f5;
  let f8 = chain 8 and f10 = chain 10 in
  let t8 = timed (r ("check " ^ q f8)) and t10 = timed (r ("check " ^ q f10)) in
  report "C4: growth from f8 to f10 (the type graph grows 4 times)" (t10 < 0.25 || t10 < 9. *. Float.max t8 0.01) (Printf.sprintf "%.3fs, %.3fs" t8 t10);
  Sys.remove f8;
  Sys.remove f10;
  (* C3: glob patterns are matched in polynomial time *)
  let dir = Filename.concat (Filename.get_temp_dir_name ()) (Printf.sprintf "rana_adv_glob_%d" (Unix.getpid ())) in
  (try Unix.mkdir dir 0o755 with Unix.Unix_error _ -> ());
  close_out (open_out (Filename.concat dir (String.make 40 'a')));
  let pat k = String.concat "" (List.init k (fun _ -> "*a")) ^ "*b" in
  expect "C3: glob with 12 stars against 40 letters" (r ("-e " ^ q (Printf.sprintf "Fail.to-result (Io.glob \"%s/%s\")" dir (pat 12)))) 0 "" 5.;
  growth "C3: glob growth" (fun k -> r ("-e " ^ q (Printf.sprintf "Fail.to-result (Io.glob \"%s/%s\")" dir (pat k)))) 8;
  Sys.remove (Filename.concat dir (String.make 40 'a'));
  Unix.rmdir dir;
  (* C5: checking a do block is about linear in its lines *)
  let do_block n =
    temp ".rncl" ("main: do {\n" ^ String.concat "" (List.init n (fun i -> Printf.sprintf "  Io.println \"%d\",\n" i)) ^ "  pure 1,\n},\n")
  in
  growth "C5: check of a do block" (fun n -> let f = do_block n in r ("check " ^ q f)) 2000;
  (* C6: formatting is about linear in the length of a line *)
  let one_line n = temp ".rncl" ("x: [" ^ String.concat " " (List.init n (fun _ -> "1")) ^ "],\n") in
  growth "C6: fmt of one long line" (fun n -> let f = one_line n in r ("fmt --check " ^ q f)) 10_000;
  (* C7: the LSP server reads a message in time linear in its size *)
  let big n =
    temp ".in"
      (frame (Printf.sprintf {|{"jsonrpc":"2.0","method":"$/noop","params":{"p":"%s"}}|} (String.make n 'x'))
      ^ frame {|{"jsonrpc":"2.0","id":3,"method":"shutdown"}|}
      ^ frame {|{"jsonrpc":"2.0","method":"exit"}|})
  in
  growth "C7: LSP reading one large message" (fun n -> let f = big n in r ("lsp < " ^ q f)) 2_000_000;
  let many n =
    let m = frame (Printf.sprintf {|{"jsonrpc":"2.0","method":"$/noop","params":{"p":"%s"}}|} (String.make 2000 'x')) in
    temp ".in" (String.concat "" (List.init n (fun _ -> m)) ^ frame {|{"jsonrpc":"2.0","id":3,"method":"shutdown"}|} ^ frame {|{"jsonrpc":"2.0","method":"exit"}|})
  in
  growth "C7: LSP reading many messages" (fun n -> let f = many n in r ("lsp < " ^ q f)) 3000;
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) !made;
  Printf.printf "%d/%d passed\n" (!total - !fails) !total;
  if !fails > 0 then exit 1
