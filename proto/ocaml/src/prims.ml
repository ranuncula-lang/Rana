(* The built-ins, by the names the prelude uses. *)
open Value

let force = Machine.force
let num = Coll.num
let flt t = match force t with Float f -> f | _ -> Diag.internal "not a Float"
let txt t = match force t with Text s -> s | _ -> Diag.internal "not a Text"
let byt t = match force t with Bytes b -> b | _ -> Diag.internal "not a Bytes"
let arr t = match force t with Array a -> a | _ -> Diag.internal "not an Array"
let seed t = match force t with Seed s -> s | _ -> Diag.internal "not a Seed"
let fields t = match force t with Con (_, fs) -> fs | _ -> Diag.internal "not a record"
let int t = Num.trunc_b (num t) (* counts and sizes: truncated toward 0 *)
let idx t = match num t with Int i -> Some i | _ -> None (* positions *)
let text s = Rt.check_len (String.length s); Text s
let bytes s = Rt.check_len (String.length s); Bytes s
let err name vs = Rt.err_v (Rt.con name vs)

let digits_count n =
  if Big.signum n < 0 then 0
  else match Big.to_int_opt n with Some k when k <= 100000 -> k | _ -> Rt.out_of_memory ()

(* ---- Float ---- *)
let canon x = if Float.is_nan x then Float.nan else x
let float x = Float (canon x)

(* C's pow gives 1 where Java's and JavaScript's give NaN *)
let pow a b = if Float.is_nan b || (Float.abs a = 1. && Float.abs b = infinity) then nan else a ** b
let whole x = Float.is_nan x || Float.abs x = infinity || Float.floor x = x

let round_even x =
  if whole x then x
  else
    let f = Float.floor x in
    let d = x -. f in
    let r = if d < 0.5 || (d = 0.5 && Float.rem f 2. = 0.) then f else f +. 1. in
    Float.copy_sign r x

let round_away x =
  if whole x then x
  else
    let a = Float.abs x in
    let f = Float.floor a in
    Float.copy_sign (if a -. f >= 0.5 then f +. 1. else f) x

let total_key x =
  let k = Int64.bits_of_float x in
  if k < 0L then Int64.logxor k Int64.max_int else k

let float_to_fixed n x =
  if Float.is_nan x || Float.abs x = infinity then Float_text.repr x
  else
    let body = Num.to_fixed (digits_count n) (Num.of_float (Float.abs x)) in
    if x < 0. && String.exists (fun c -> c >= '1' && c <= '9') body then "-" ^ body else body

(* ---- randomness: concatenate k 64-bit values, with rejection (reference "Random numbers") ---- *)
let two64 = Big.shift_left Big.one 64

let random_int lo hi s =
  let lo, hi = if Big.compare lo hi > 0 then (hi, lo) else (lo, hi) in
  let n = Big.add (Big.sub hi lo) Big.one in
  let k = (Big.bit_length n + 63) / 64 in
  let total = Big.shift_left Big.one (64 * k) in
  let limit = Big.sub total (Big.rem total n) in
  let rec draw i x s =
    if i = k then (x, s)
    else
      let v, s = Xoshiro.next s in
      let v = Big.of_int64 v in
      draw (i + 1) (Big.add (Big.shift_left x 64) (if Big.signum v < 0 then Big.add v two64 else v)) s
  in
  let rec go s =
    let x, s = draw 0 Big.zero s in
    if Big.compare x limit < 0 then (Big.add lo (Big.rem x n), s) else go s
  in
  go s

(* ---- Io ---- *)
let sys_err path : Platform.sys_err -> value = function
  | Not_found_ -> Rt.con "FileNotFound" [ Text path ]
  | Denied -> Rt.con "PermissionDenied" [ Text path ]
  | Other m -> Rt.io_error m

let result path r ok = match r with Ok x -> Rt.ok (ok x) | Error e -> Rt.err_v (sys_err path e)

(* a line of standard input without its \n or \r\n *)
let chomp s =
  if String.ends_with ~suffix:"\r\n" s then String.sub s 0 (String.length s - 2)
  else if String.ends_with ~suffix:"\n" s then String.sub s 0 (String.length s - 1)
  else s

let chomp_lf s = if String.ends_with ~suffix:"\n" s then String.sub s 0 (String.length s - 1) else s

(* Test.run-io: run a computation with these lines as standard input and give the lines it wrote *)
let run_io lines comp =
  let input = String.concat "" (List.map (fun t -> txt t ^ "\n") (Machine.items lines)) in
  let pos = ref 0 and buf = Buffer.create 64 in
  let rest stop = let s = String.sub input !pos (stop - !pos) in pos := stop; s in
  let out = !Rt.out and err = !Rt.err and line = !Rt.read_line and all = !Rt.read_all in
  Rt.out := Buffer.add_string buf;
  Rt.err := ignore;
  Rt.read_line :=
    (fun () -> match String.index_from_opt input !pos '\n' with Some e -> Some (rest (e + 1)) | None -> None);
  Rt.read_all := (fun () -> rest (String.length input));
  let restore () = Rt.out := out; Rt.err := err; Rt.read_line := line; Rt.read_all := all in
  let v = Fun.protect ~finally:restore (fun () -> Machine.run_eff comp Stdio_base) in
  let written = Buffer.contents buf in
  let lines = if written = "" then [] else String.split_on_char '\n' (chomp_lf written) in
  Rt.pair { v = Rt.texts lines; m = 0 } { v; m = 0 }

let deep_calls = ref 0

(* ---- the table ---- *)
let table : (string, prim) Hashtbl.t = Hashtbl.create 512

let () =
  let p name parity fn = Hashtbl.replace table name { name; parity; strict_args = Prim_sigs.strict_bits name parity; op = Prim_sigs.op name; fn } in
  let const name v = p name 0 (fun _ -> v) in
  let n1 name f = p name 1 (fun a -> f (num a.(0))) in
  let n2 name f = p name 2 (fun a -> let x = num a.(0) in f x (num a.(1))) in
  let f1 name f = p name 1 (fun a -> float (f (flt a.(0)))) in
  let f2 name f = p name 2 (fun a -> let x = flt a.(0) in float (f x (flt a.(1)))) in
  let fc name (f : float -> float -> bool) = p name 2 (fun a -> let x = flt a.(0) in Rt.bool (f x (flt a.(1)))) in
  let t1 name f = p name 1 (fun a -> f (txt a.(0))) in
  let t2 name f = p name 2 (fun a -> let x = txt a.(0) in f x (txt a.(1))) in
  let action ?(fails = false) ?(stdio = false) name arity run =
    let act = { key = name; fails; stdio; run } in
    if arity = 0 then const name (Io_act (act, Rt.no_args))
    else Hashtbl.replace table name { name; parity = arity; strict_args = 0; op = 0; fn = (fun a -> Io_act (act, a)) }
  in
  List.iter (fun (name, arity, fn) -> p name arity fn) Coll.list;

  (* ---- Num ---- *)
  let cmp name f = n2 name (fun x y -> Rt.bool (f (Num.compare x y))) in
  n2 "#Num.add" Num.add;
  n2 "#Num.sub" Num.sub;
  n2 "#Num.mul" Num.mul;
  n2 "#Num.divide" Num.div;
  n2 "Num.quot" (fun x y -> if Num.is_zero y then Num.zero else fst (Num.ediv x y));
  n2 "#Num.mod" (fun x y -> if Num.is_zero y then Num.zero else snd (Num.ediv x y));
  n2 "Num.checked-div" (fun x y -> if Num.is_zero y then err "DivisionByZero" [] else Rt.ok (Num.div x y));
  n2 "Num.checked-mod" (fun x y -> if Num.is_zero y then err "DivisionByZero" [] else Rt.ok (snd (Num.ediv x y)));
  n2 "#Num.pow" (fun x e ->
      let e = Num.trunc_b e in
      (* the size of the result is estimated before it is made *)
      if Big.bit_length e <= 40 && not (Num.is_zero x) then
        Rt.check_alloc
          (float_of_int (Big.bit_length (Num.num x) + Big.bit_length (Num.den x)) *. Float.abs (Big.to_float e) /. 8.);
      Num.pow x e ~too_big:Rt.out_of_memory);
  n1 "#Num.neg" Num.neg;
  cmp "#Num.eq?" (fun c -> c = 0);
  cmp "#Num.lt?" (fun c -> c < 0);
  cmp "#Num.gt?" (fun c -> c > 0);
  cmp "#Num.le?" (fun c -> c <= 0);
  cmp "#Num.ge?" (fun c -> c >= 0);
  n2 "#Num.compare" (fun x y -> Rt.order (Num.compare x y));
  n1 "#Num.to-text" (fun x -> text (Num.show x));
  n1 "Num.to-float" (fun x -> Float (Num.to_float x));
  n2 "Num.to-fixed" (fun n x -> text (Num.to_fixed (digits_count (Num.trunc_b n)) x));
  n1 "Num.integer?" (fun x -> Rt.bool (Num.is_int x));
  n1 "Num.numerator" (fun x -> Num.of_big (Num.num x));
  n1 "Num.denominator" (fun x -> Num.of_big (Num.den x));
  n1 "#Num.trunc" Num.trunc;
  n1 "#Num.floor" Num.floor;
  n1 "#Num.ceil" Num.ceil;
  n1 "#Num.round" (Num.round ~even:true);
  n1 "#Num.round-away" (Num.round ~even:false);

  (* ---- Float, Math ---- *)
  f2 "#Float.add" ( +. );
  f2 "#Float.sub" ( -. );
  f2 "#Float.mul" ( *. );
  f2 "#Float.div" ( /. );
  f2 "#Float.mod" (fun a b -> let q = Float.abs b in a -. (q *. Float.floor (a /. q)));
  f2 "#Float.pow" pow;
  f2 "Math.pow" pow;
  (* ~ and abs change only the sign bit *)
  p "#Float.neg" 1 (fun a -> Float (Int64.float_of_bits (Int64.logxor (Int64.bits_of_float (flt a.(0))) Int64.min_int)));
  p "#Float.abs" 1 (fun a -> Float (Int64.float_of_bits (Int64.logand (Int64.bits_of_float (flt a.(0))) Int64.max_int)));
  fc "#Float.eq?" ( = );
  fc "#Float.lt?" ( < );
  fc "#Float.gt?" ( > );
  fc "#Float.le?" ( <= );
  fc "#Float.ge?" ( >= );
  p "#Float.to-text" 1 (fun a -> text (Float_text.repr (flt a.(0))));
  p "#Float.inspect" 1 (fun a -> text (Float_text.show (flt a.(0))));
  p "Float.to-fixed" 2 (fun a -> text (float_to_fixed (int a.(0)) (flt a.(1))));
  p "Float.to-num" 1 (fun a -> Num.of_float (flt a.(0)));
  const "#Float.nan" (Float Float.nan);
  const "#Float.inf" (Float infinity);
  p "Float.total-compare" 2 (fun a -> Rt.order (Int64.compare (total_key (flt a.(0))) (total_key (flt a.(1)))));
  f1 "#Math.sqrt" sqrt;
  f1 "#Math.exp" exp;
  f1 "#Math.log" log;
  f1 "#Math.sin" sin;
  f1 "#Math.cos" cos;
  f1 "#Math.tan" tan;
  const "#Math.pi" (Float 0x1.921fb54442d18p+1);
  const "#Math.e" (Float 2.718281828459045);
  f1 "#Math.floor" Float.floor;
  f1 "#Math.ceil" Float.ceil;
  f1 "#Math.round" round_even;
  f1 "#Math.round-away" round_away;

  (* ---- Text ---- *)
  let maybe_t = function None -> !Rt.none | Some s -> Rt.some_v (text s) in
  let tc name f = t2 name (fun x y -> Rt.bool (f (String.compare x y))) in
  p "#Test.eq-reason" 3 (fun a ->
      text (Printf.sprintf "%s: actual %s, expected %s" (txt a.(0)) (txt a.(1)) (txt a.(2))));
  t2 "#Text.concat" (fun x y -> Rt.check_len (String.length x + String.length y); Text (x ^ y));
  t1 "#Text.length" (fun s -> Int (Grapheme.length s));
  p "Text.get" 2 (fun a -> maybe_t (Option.bind (idx a.(0)) (Text_fns.nth (txt a.(1)))));
  p "Text.slice" 3 (fun a ->
      match (idx a.(0), idx a.(1)) with Some x, Some y -> maybe_t (Text_fns.slice (txt a.(2)) x y) | _ -> !Rt.none);
  t1 "Text.code-points" (fun s -> Rt.list (List.map (fun c -> Int c) (Array.to_list (Cp.array s))));
  p "Text.from-code-points" 1 (fun a ->
      let b = Buffer.create 64 in
      let add t =
        match force t with
        | Int n when n >= 0 && n <= 0x10ffff && not (n >= 0xd800 && n <= 0xdfff) ->
          Cp.add b n; Rt.check_len (Buffer.length b); true
        | _ -> false
      in
      if List.for_all add (Machine.items a.(0)) then Rt.ok (text (Buffer.contents b)) else err "OutOfRange" []);
  t1 "Text.to-num" (fun s ->
      match Numlit.parse s with
      | N q -> Rt.ok q
      | Too_big -> err "OutOfRange" []
      | _ -> err "InvalidNumber" []);
  let join sep parts =
    Rt.check_alloc
      (List.fold_left (fun n x -> n +. float_of_int (String.length x + String.length sep)) 0. parts);
    text (String.concat sep parts)
  in
  tc "#Text.eq?" (fun c -> c = 0);
  tc "#Text.lt?" (fun c -> c < 0);
  tc "#Text.gt?" (fun c -> c > 0);
  tc "#Text.le?" (fun c -> c <= 0);
  tc "#Text.ge?" (fun c -> c >= 0);
  t2 "#Text.compare" (fun x y -> Rt.order (String.compare x y));
  (* written with Machine.need, to compare with the built-ins that are called again (see machine.ml) *)
  p "Text.join" 2 (fun a ->
      let rec go acc l =
        Machine.need l (function
          | Con (_, [| h; r |]) -> Machine.need h (fun v -> go ((match v with Text s -> s | _ -> Diag.internal "not a Text") :: acc) r)
          | _ -> Machine.need a.(0) (function Text sep -> join sep (List.rev acc) | _ -> Diag.internal "not a Text"))
      in
      go [] a.(1));
  t2 "Text.split" (fun sep s -> Rt.texts (Text_fns.split sep s));
  t1 "Text.lines" (fun s -> Rt.texts (Text_fns.lines s));
  t1 "Text.words" (fun s -> Rt.texts (Text_fns.words s));
  t1 "Text.graphemes" (fun s ->
      (* the list is about a hundred bytes a cluster: checked before it is made *)
      Rt.check_alloc (float_of_int (Grapheme.length s) *. 100.);
      Rt.texts (Text_fns.graphemes s));
  t1 "Text.trim" (fun s -> text (Text_fns.trim_end (Text_fns.trim_start s)));
  t1 "Text.trim-start" (fun s -> text (Text_fns.trim_start s));
  t1 "Text.trim-end" (fun s -> text (Text_fns.trim_end s));
  t1 "Text.upper" (fun s -> text (Text_fns.upper s));
  t1 "Text.lower" (fun s -> text (Text_fns.lower s));
  t2 "Text.starts-with?" (fun x s -> Rt.bool (Text_fns.starts_with x s));
  t2 "Text.ends-with?" (fun x s -> Rt.bool (Text_fns.ends_with x s));
  t2 "Text.contains?" (fun x s -> Rt.bool (Text_fns.contains x s));
  t2 "Text.index-of" (fun x s -> match Text_fns.index_of x s with None -> !Rt.none | Some i -> Rt.some_v (Int i));
  p "Text.replace" 3 (fun a ->
      let from = txt a.(0) and s = txt a.(2) in
      if from = "" then Text s else join (txt a.(1)) (Text_fns.split from s));
  p "Text.repeat" 2 (fun a ->
      let n = int a.(0) and s = txt a.(1) in
      if Big.signum n <= 0 || s = "" then Text ""
      else begin
        let size = Big.to_float n *. float_of_int (String.length s) in
        Rt.check_alloc size;
        if size > 536870912. || size > float_of_int Sys.max_string_length then Rt.out_of_memory ()
        else begin
          let m = String.length s in
          let b = Bytes.create (int_of_float size) in
          for i = 0 to (Bytes.length b / m) - 1 do Bytes.blit_string s 0 b (i * m) m done;
          Text (Bytes.unsafe_to_string b)
        end
      end);
  t1 "#Text.reverse" (fun s -> text (Text_fns.reverse s));
  let pad name f =
    p name 3 (fun a ->
        let w = int a.(0) and fill = txt a.(1) and s = txt a.(2) in
        if Big.signum w <= 0 || fill = "" then Text s
        else begin
          let len = Grapheme.length s in
          if Big.compare w (Big.of_int len) <= 0 then Text s
          else begin
            let per = float_of_int (String.length fill) /. float_of_int (max 1 (Grapheme.length fill)) in
            Rt.check_alloc (float_of_int (String.length s) +. ((Big.to_float w -. float_of_int len) *. per));
            match Big.to_int_opt w with
            | Some w when w < 1 lsl 28 -> text (f w fill s)
            | _ -> Rt.out_of_memory ()
          end
        end)
  in
  pad "Text.pad-start" Text_fns.pad_start;
  pad "Text.pad-end" Text_fns.pad_end;
  t1 "#Text.empty?" (fun s -> Rt.bool (s = ""));
  t1 "#Text.quote" (fun s -> text (Text_fns.quote s));
  t1 "#inspect-field" (fun s -> text (Text_fns.show_field s));

  (* ---- Json, Url, Time ---- *)
  t1 "#Json.parse" Json_fns.parse;
  p "#Json.write" 1 (fun a -> text (Json_fns.write (force a.(0)) false));
  p "#Json.write-pretty" 1 (fun a -> text (Json_fns.write (force a.(0)) true));
  p "#Json.of-float" 1 (fun a -> Json_fns.of_float (flt a.(0)));
  let url_error f = try f () with Url_fns.Bad m -> err "InvalidUrl" [ Text m ] in
  let time_error f = try f () with Time_fns.Bad m -> err "InvalidTime" [ Text m ] in
  t1 "#Url.parse" (fun s ->
      url_error (fun () ->
          let u = Url_fns.parse s in
          let port = match u.port with None -> !Rt.none | Some d -> Rt.some_v (Num.of_big (Big.parse d)) in
          let query = Rt.list (List.map (fun (k, v) -> Rt.pair { v = Text k; m = 0 } { v = Text v; m = 0 }) u.query) in
          Rt.ok (Rt.con "Url.Url" [ Text u.scheme; Text u.host; port; Text u.path; query; Rt.maybe_text u.fragment ])));
  p "#Url.write" 1 (fun a ->
      let f = fields a.(0) in
      let maybe g t = match fields t with [| x |] -> Some (g x) | _ -> None in
      let pair t = let k, v = Coll.to_pair t in (txt k, txt v) in
      text
        (Url_fns.write
           { scheme = txt f.(0); host = txt f.(1); port = maybe (fun x -> Num.show (num x)) f.(2); path = txt f.(3);
             query = List.map pair (Machine.items f.(4)); fragment = maybe txt f.(5) }));
  t1 "#Url.segments" (fun s -> Rt.texts (Url_fns.segments s));
  t1 "#Url.encode" (fun s -> text (Url_fns.encode s));
  t1 "#Url.decode" (fun s -> url_error (fun () -> Rt.ok (text (Url_fns.decode s))));
  n2 "#Time.of-ms" (fun off ms ->
      let f = Time_fns.of_ms off ms in
      Rt.con "Time.DateTime"
        (Num.of_big f.year :: List.map (fun x -> Int x) [ f.month; f.day; f.hour; f.minute; f.second; f.ms ]));
  p "#Time.to-ms" 2 (fun a ->
      let f = Array.map num (fields a.(1)) in
      time_error (fun () ->
          Rt.ok (Time_fns.to_ms (num a.(0)) (Time_fns.fields f.(0) f.(1) f.(2) f.(3) f.(4) f.(5) f.(6)))));
  p "#Time.weekday" 1 (fun a ->
      let f = fields a.(0) in
      Int (Time_fns.weekday (num f.(0)) (num f.(1)) (num f.(2))));
  t1 "#Time.parse-iso" (fun s -> time_error (fun () -> Rt.ok (Time_fns.parse_iso s)));
  n2 "#Time.write-iso" (fun off ms -> text (Time_fns.write_iso off ms));
  action "Io.utc-offset" 0 (fun _ -> Int (!Platform.utc_offset_minutes ()));

  (* ---- Path ---- *)
  let path1 name f = t1 name (fun s -> Rt.maybe_text (f s)) in
  let path2 name f = t2 name (fun x s -> text (f x s)) in
  path2 "Path.join" Path_fns.join;
  p "Path.join-all" 1 (fun a -> text (Path_fns.join_all (List.map txt (Machine.items a.(0)))));
  t1 "Path.split" (fun s -> Rt.texts (Path_fns.split s));
  path1 "Path.parent" Path_fns.parent;
  path1 "Path.name" Path_fns.name;
  path1 "Path.stem" Path_fns.stem;
  path1 "Path.extension" Path_fns.extension;
  path2 "Path.with-name" Path_fns.with_name;
  path2 "Path.with-stem" Path_fns.with_stem;
  path2 "Path.with-extension" Path_fns.with_extension;
  t1 "Path.absolute?" (fun s -> Rt.bool (Path_fns.absolute s));
  t1 "Path.normalize" (fun s -> text (Path_fns.normalize s));
  t2 "Path.relative-to" (fun b s -> Rt.maybe_text (Path_fns.relative_to b s));
  t2 "Path.under?" (fun b s -> Rt.bool (Path_fns.under b s));

  (* ---- Array, Bytes ---- *)
  const "Array.empty" (Array [||]);
  p "Array.push" 2 (fun a -> Array (Array.append (arr a.(1)) [| a.(0) |]));
  p "Array.get" 2 (fun a ->
      let xs = arr a.(1) in
      match idx a.(0) with Some i when i >= 0 && i < Array.length xs -> Rt.some xs.(i) | _ -> !Rt.none);
  p "Array.set" 3 (fun a ->
      let xs = arr a.(2) in
      match idx a.(0) with
      | Some i when i >= 0 && i < Array.length xs ->
        let c = Array.copy xs in
        c.(i) <- a.(1);
        Rt.some_v (Array c)
      | _ -> !Rt.none);
  p "#Array.length" 1 (fun a -> Int (Array.length (arr a.(0))));
  p "#Array.to-list" 1 (fun a -> Rt.list_of (Array.to_list (arr a.(0))));
  p "Array.of" 1 (fun a -> Array (Array.of_list (Machine.items a.(0))));
  p "#List.concat" 1 (fun a -> Rt.list_of (List.concat_map Machine.items (Machine.items a.(0))));
  p "#Bytes.length" 1 (fun a -> Int (String.length (byt a.(0))));
  p "Bytes.get" 2 (fun a ->
      let b = byt a.(1) in
      match idx a.(0) with
      | Some i when i >= 0 && i < String.length b -> Rt.some_v (Int (Char.code b.[i]))
      | _ -> !Rt.none);
  p "Bytes.slice" 3 (fun a ->
      let b = byt a.(2) in
      match (idx a.(0), idx a.(1)) with
      | Some x, Some y when x >= 0 && x <= y && y <= String.length b -> Rt.some_v (bytes (String.sub b x (y - x)))
      | _ -> !Rt.none);
  p "#Bytes.concat" 2 (fun a ->
      let x = byt a.(0) and y = byt a.(1) in
      Rt.check_len (String.length x + String.length y);
      Bytes (x ^ y));
  p "Bytes.of" 1 (fun a ->
      let b = Buffer.create 64 in
      let low8 t =
        match num t with
        | Int i -> i land 255
        | n -> Int64.to_int (Int64.logand (Big.to_int64_wrap (Num.trunc_b n)) 255L)
      in
      List.iter (fun t -> Buffer.add_char b (Char.chr (low8 t))) (Machine.items a.(0));
      bytes (Buffer.contents b));
  p "Bytes.to-nums" 1 (fun a ->
      Rt.list (List.map (fun c -> Int (Char.code c)) (List.of_seq (String.to_seq (byt a.(0))))));
  t1 "Bytes.of-text" (fun s -> bytes s);
  p "Bytes.to-text" 1 (fun a ->
      let b = byt a.(0) in
      if Platform.valid b then Rt.ok (text b) else err "InvalidUtf8" []);
  let concat_bytes sep f b =
    String.concat sep (List.map (fun c -> f (Char.code c)) (List.of_seq (String.to_seq b)))
  in
  p "Bytes.to-hex" 1 (fun a -> text (concat_bytes "" (Printf.sprintf "%02x") (byt a.(0))));
  t1 "Bytes.of-hex" (fun s ->
      if String.length s mod 2 <> 0 || not (Lexer.string_forall Numlit.is_hex s) then err "InvalidNumber" []
      else
        let d i = Numlit.digit s.[i] in
        Rt.ok (bytes (String.init (String.length s / 2) (fun i -> Char.chr ((d (2 * i) * 16) + d ((2 * i) + 1))))));
  p "#Bytes.eq?" 2 (fun a -> Rt.bool (byt a.(0) = byt a.(1)));
  p "#Bytes.compare" 2 (fun a -> Rt.order (String.compare (byt a.(0)) (byt a.(1))));
  p "#Bytes.inspect" 1 (fun a -> text ("Bytes.of [" ^ concat_bytes " " string_of_int (byt a.(0)) ^ "]"));

  (* ---- evaluation order, debugging, randomness ---- *)
  p "strict" 2 (fun a -> Tail_force a.(1));
  p "#strict" 2 (fun a -> Tail_force a.(1));
  p "strict-deep" 1 (fun a ->
      (* a value already visited is marked with the number of this call *)
      incr deep_calls;
      let mark = !deep_calls in
      let rec visit t =
        match t.v with
        | Ind (_, m) when m = mark -> None
        | Ind (u, _) -> visit u
        | v -> t.v <- Ind ({ v; m = 0 }, mark); Some v
      in
      let rec go = function
        | [] -> ()
        | t :: work -> (
          ignore (force t);
          match visit t with
          | Some (Con (_, fs) | Array fs) -> go (Array.fold_right List.cons fs work)
          | Some (Tree t) -> go (List.fold_right (fun (k, v) l -> k :: v :: l) (Coll.to_list t) work)
          | _ -> go work)
      in
      go [ a.(0) ];
      Tail_force a.(0));
  p "Debug.trace" 2 (fun a -> !Rt.err (txt a.(0) ^ "\n"); Tail_force a.(1));
  p "Random.seed-of" 1 (fun a -> Seed (Xoshiro.seed_of (Big.to_int64_wrap (int a.(0)))));
  p "#Random.int" 3 (fun a ->
      let n, s = random_int (int a.(0)) (int a.(1)) (seed a.(2)) in
      Rt.pair { v = Num.of_big n; m = 0 } { v = Seed s; m = 0 });
  p "#Random.float" 1 (fun a -> let x, s = Xoshiro.float (seed a.(0)) in Rt.pair { v = Float x; m = 0 } { v = Seed s; m = 0 });
  p "#Regex.pattern" 1 (fun a -> match force a.(0) with Regex s -> Text s | _ -> Diag.internal "not a Regex");
  t1 "#Regex.checked" (fun s -> Regex s);
  let engines : (string, (Rx.engine, string) result) Hashtbl.t = Hashtbl.create 16 in
  let engine pat =
    match Hashtbl.find_opt engines pat with
    | Some e -> e
    | None ->
      let e = try Ok (!Rx.make pat) with Rx.Error m -> Error m in
      Hashtbl.replace engines pat e;
      e
  in
  (Desugar.regex_error := fun pat -> match engine pat with Ok _ -> None | Error m -> Some m);
  let re t = match force t with
    | Regex pat -> (match engine pat with Ok e -> e | Error m -> Diag.internal ("an invalid pattern in a Regex: " ^ m))
    | _ -> Diag.internal "not a Regex" in
  let texts l = Rt.list (List.map (fun s -> Text s) l) in
  t1 "Regex.compile" (fun s -> match engine s with Ok _ -> Rt.ok (Regex s) | Error m -> Rt.err_v (Rt.con "InvalidRegex" [ Text m ]));
  p "Regex.matches?" 2 (fun a -> Rt.bool ((re a.(0)).whole (txt a.(1))));
  p "Regex.find" 2 (fun a -> Rt.maybe_text (Rx.find (re a.(0)) (txt a.(1))));
  p "Regex.find-all" 2 (fun a -> texts (Rx.find_all (re a.(0)) (txt a.(1))));
  p "Regex.groups" 2 (fun a ->
      match Rx.groups (re a.(0)) (txt a.(1)) with
      | None -> !Rt.none
      | Some l -> Rt.some_v (Rt.list (List.map Rt.maybe_text l)));
  p "Regex.named-groups" 2 (fun a ->
      match Rx.named_groups (re a.(0)) (txt a.(1)) with
      | None -> !Rt.none
      | Some l -> Rt.some_v (Tree (Coll.of_sorted (List.map (fun (k, v) -> ({ v = Text k; m = 0 }, { v = Text v; m = 0 })) l))));
  p "Regex.replace" 3 (fun a -> Text (Rx.replace (re a.(0)) (txt a.(1)) (txt a.(2))));
  p "Regex.split" 2 (fun a -> texts (Rx.split (re a.(0)) (txt a.(1))));

  (* ---- Io ---- *)
  let write name f = action name 1 ~stdio:true (fun a -> f (txt a.(0)); !Rt.unit) in
  write "Io.print" (fun s -> !Rt.out s);
  write "Io.println" (fun s -> !Rt.out (s ^ "\n"));
  write "Io.eprint" (fun s -> !Rt.err s);
  write "Io.eprintln" (fun s -> !Rt.err (s ^ "\n"));
  action "Io.read-line" 0 ~stdio:true (fun _ ->
      Rt.maybe_text (Option.map (fun l -> chomp (Cp.decode_lossy l)) (!Rt.read_line ())));
  action "Io.read-all" 0 ~stdio:true (fun _ -> text (Cp.decode_lossy (!Rt.read_all ())));
  action "Io.read-all-bytes" 0 (fun _ -> Bytes (!Rt.read_all ()));
  let file name arity f = action name arity ~fails:true (fun a -> let path = txt a.(0) in f path a) in
  let unit_ () = !Rt.unit in
  file "Io.read-file" 1 (fun path _ ->
      match Platform.read_file path with
      | Ok b when Platform.valid b -> Rt.ok (text b)
      | Ok _ -> Rt.err_v (Rt.io_error (path ^ ": not valid UTF-8"))
      | Error e -> Rt.err_v (sys_err path e));
  file "Io.read-bytes" 1 (fun path _ -> result path (Platform.read_file path) (fun b -> Bytes b));
  file "Io.write-bytes" 2 (fun path a -> result path (Platform.write_file path (byt a.(1))) unit_);
  file "Io.write-file" 2 (fun path a -> result path (Platform.write_file path (txt a.(1))) unit_);
  action "Io.args" 0 (fun _ -> Rt.texts !Rt.args);
  action "#entry-failed" 1 (fun a -> !Rt.err ("failed: " ^ txt a.(0) ^ "\n"); raise (Rt.Exit_code 1));
  action "Io.exit" 1 (fun a ->
      (* values outside 0..255 (and non-integers) give 1 *)
      raise (Rt.Exit_code (match force a.(0) with Int c when c >= 0 && c <= 255 -> c | _ -> 1)));
  file "Io.run" 3 (fun prog a ->
      let args = List.map txt (Machine.items a.(1)) in
      let input = txt a.(2) in
      result prog
        (Platform.attempt prog (fun () -> !Platform.run_program prog args input))
        (fun (code, out, err) -> Rt.con "Run" [ Int code; Text (Cp.decode_lossy out); Text (Cp.decode_lossy err) ]));
  action "#Io.sleep" 1 (fun a -> !Platform.sleep_ms (Float.max 0. (Big.to_float (int a.(0)))); !Rt.unit);
  action "Io.now" 0 (fun _ -> Num.of_int64 (Int64.of_float (Float.floor (!Platform.now_ms ()))));
  action "Io.monotonic" 0 (fun _ -> Num.make (Big.of_int64 (!Platform.monotonic_ns ())) (Big.of_int 1000000));
  action "#Io.seed" 0 (fun _ ->
      let s = Xoshiro.of_bytes (!Platform.random_bytes 32) in
      Seed (if Array.for_all (( = ) 0L) s then Xoshiro.seed_of 0L else s));
  action "Io.env" 1 (fun a -> Rt.maybe_text (Platform.getenv (txt a.(0))));
  file "Io.list-dir" 1 (fun path _ -> result path (Platform.list_dir path) Rt.texts);
  file "Io.remove-file" 1 (fun path _ -> result path (Platform.remove_file path) unit_);
  file "Io.make-dir" 1 (fun path _ -> result path (Platform.make_dir path) unit_);
  let test name f = action name 1 (fun a -> Rt.bool (f (txt a.(0)))) in
  test "Io.exists?" Platform.exists;
  test "Io.file?" Platform.is_file;
  test "Io.dir?" Platform.is_dir;
  action "Io.current-dir" 0 (fun _ -> text (Sys.getcwd ()));
  file "Io.glob" 1 (fun pat _ ->
      match
        Path_fns.glob pat ~list_dir:Platform.glob_names ~is_dir:Platform.is_dir ~is_link:!Platform.lstat_link
          ~exists:Platform.exists
      with
      | Ok l -> Rt.ok (Rt.texts l)
      | Error dir -> (
        match Platform.names_in dir with
        | Error e -> Rt.err_v (sys_err dir e)
        | Ok _ -> Rt.err_v (Rt.io_error dir)));
  file "Io.real-path" 1 (fun path _ -> result path (Platform.real_path_of path) text);

  (* ---- Eff ---- *)
  p "#Eff.pure" 1 (fun a -> Io_pure a.(0));
  p "#Eff.then" 2 (fun a -> Io_then (a.(0), a.(1)));
  p "#Eff.add-io" 1 (fun a -> Tail_force a.(0));
  p "#Io.all" 1 (fun a -> Io_all a.(0));
  p "Eff.run" 1 (fun a -> Tail_run a.(0));
  p "Test.run-io" 2 (fun a -> run_io a.(0) a.(1))

(* the names of values of `(has ...)` types carry numbers *)
let dynamic name =
  match String.index_opt name ':' with
  | Some k when String.starts_with ~prefix:"#has-" name ->
    let arg = String.sub name (k + 1) (String.length name - k - 1) in
    let on_dict f = { name; parity = 1; strict_args = 1; op = 0; fn = (fun a -> f (arr a.(0))) } in
    Some
      (match String.sub name 0 k with
      | "#has-get" -> let i = int_of_string arg in on_dict (fun d -> Tail_force d.(i))
      | "#has-pack" ->
        { name; parity = int_of_string arg; strict_args = 0; op = 0; fn = (fun a -> Array (Array.copy a)) }
      | _ ->
        let ix = List.filter_map int_of_string_opt (String.split_on_char ',' arg) in
        on_dict (fun d -> Array (Array.of_list (d.(0) :: List.map (fun i -> d.(i)) ix))))
  | _ -> None

let find name =
  match Hashtbl.find_opt table name with
  | Some p -> p
  | None -> (
    match (dynamic name, Hashtbl.find_opt Extern.specs name) with
    | Some p, _ -> p
    | None, Some x -> { name; parity = 0; strict_args = 0; op = 0; fn = (fun _ -> Extern.value x) }
    | None, None ->
      let arity = match Prim_sigs.find name with Some (_, n) -> n | None -> 0 in
      let missing _ =
        Diag.runtime_code "R0998" (Printf.sprintf "the built-in `%s` is not part of this prototype" name)
      in
      if Prim_sigs.is_io_action name && arity = 0 then
        { name; parity = 0; strict_args = 0; op = 0;
          fn = (fun _ -> Io_act ({ key = name; fails = false; stdio = false; run = missing }, Rt.no_args)) }
      else if arity = 0 then Diag.internal ("no built-in " ^ name)
      else { name; parity = arity; strict_args = 0; op = 0; fn = missing })
