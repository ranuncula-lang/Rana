(* `rana fmt-cases FILE...`: for each file that can be parsed, the formatted source must have the same syntax tree and
   must not change when it is formatted again; where FILE.rana has a FILE.expected beside it, the result must be that.
   The same checks as rana.FmtTest of the Scala implementation; blocks of code in a .typ file are read too. *)

(* equal but for the positions, which point into the two sources *)
let same_tree (src1, t1) (src2, t2) =
  let rec same a b =
    if Obj.is_int a || Obj.is_int b then a == b
    else
      let tag = Obj.tag a and n = Obj.size a in
      if tag <> Obj.tag b then false
      else if tag >= Obj.no_scan_tag then compare a b = 0
      else if n = 2 && Obj.field a 0 == Obj.repr src1 then Obj.field b 0 == Obj.repr src2
      else n = Obj.size b && Seq.for_all (fun i -> same (Obj.field a i) (Obj.field b i)) (Seq.init n Fun.id)
  in
  same (Obj.repr t1) (Obj.repr t2)

let parse internal name text =
  let src = Source.make name text in
  (src, Driver.parse ~internal src)

let blocks text =
  let rec go out cur = function
    | [] -> List.rev out
    | l :: r when String.starts_with ~prefix:"```" l -> (
      match cur with None -> go out (Some []) r | Some ls -> go (String.concat "\n" (List.rev ls) :: out) None r)
    | l :: r -> go out (Option.map (List.cons l) cur) r
  in
  go [] None (String.split_on_char '\n' text)

let main files =
  let ok = ref 0 and bad = ref 0 and skipped = ref 0 in
  let report name = function
    | None -> incr ok
    | Some msg -> incr bad; Printf.printf "FAIL %s: %s\n" name msg
  in
  let check ?(internal = false) name text =
    match parse internal name text with
    | exception Diag.Error _ -> incr skipped
    | tree ->
      let out = Fmt.format text in
      report name
        (match parse internal name out with
         | exception Diag.Error e -> Some ("the formatted source cannot be parsed: " ^ Diag.render_err e)
         | tree2 when not (same_tree tree tree2) -> Some "the syntax tree changed"
         | _ when Fmt.format out <> out -> Some "formatted again, it changes"
         | _ -> None)
  in
  List.iter
    (fun (a, b) ->
      report (a ^ " / " ^ b)
        (if same_tree (parse false "a" a) (parse false "b" b) then Some "these trees are not the same" else None))
    [ ("main: 1,", "main: 2,"); ("main: f x y,", "main: f (x y),"); ("main: [1 2],", "main: Array.of [1 2],");
      ("f: \\x. + x 1,", "f: \\x y. + x 1,") ];
  List.iter
    (fun f ->
      let bytes = Platform.read_bytes f in
      if Filename.check_suffix f ".typ" then
        List.iteri (fun i b -> check (Printf.sprintf "%s, example %d" f (i + 1)) (b ^ "\n")) (blocks bytes)
      else
        match Driver.decode f bytes with
        | exception Diag.Error _ -> incr skipped
        | text ->
          let text = Case_runner.fill_version text in
          check ~internal:(Filename.basename f = "prelude.rana") f text;
          let expected = Filename.remove_extension f ^ ".expected" in
          if Platform.exists expected then
            report (f ^ " (expected)")
              (let got = Fmt.format text in
               if got = Platform.read_bytes expected then None else Some ("the result is\n" ^ got)))
    files;
  Printf.printf "%d/%d passed\n" !ok (!ok + !bad);
  Printf.eprintf "%d cannot be parsed and were skipped\n" !skipped
