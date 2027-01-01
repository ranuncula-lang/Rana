(* JSON: reading into `Json` values and writing them. Both work with stacks of their own, so deeply nested documents
   do not use the host stack. Objects are Maps ordered as `compare` orders Text. *)
open Value

let con name vs = Con (Rt.ctor ("Json." ^ name), vs)
let of_ name v = con name [| { v; m = 0 } |]

exception Bad of string
exception Too_large

type item = { is_object : bool; mutable key : string; mutable items : (string * value) list (* reversed *) }

(* the number with these digits times 10 to the power e10 *)
let number digits e10 neg =
  let m = Big.parse digits in
  let m = if neg then Big.neg m else m in
  if e10 >= 0 then Num.of_big (Big.mul m (Big.pow10 e10)) else Num.make m (Big.pow10 (-e10))

let parse s =
  let n = String.length s in
  let i = ref 0 in
  let where at =
    let line = ref 1 and col = ref 1 in
    for k = 0 to min at n - 1 do
      if s.[k] = '\n' then begin incr line; col := 1 end
      else if k + 1 > n - 1 || Char.code s.[k + 1] land 0xc0 <> 0x80 then incr col
    done;
    Printf.sprintf "line %d, column %d" !line !col
  in
  let fail at msg = raise (Bad (where at ^ ": " ^ msg)) in
  let what at =
    if at >= n then "the end of the input"
    else
      let c = Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar s at)) in
      if c < 0x20 || c = 0x7f then Printf.sprintf "U+%04X" c else "'" ^ Cp.str c ^ "'"
  in
  let is c = !i < n && s.[!i] = c in
  let skip_ws () = while !i < n && Text_fns.is_space s.[!i] do incr i done in
  let digit at = at < n && Numlit.is_dec s.[at] in
  let hex4 at =
    if at + 4 > n then fail at "expected four hexadecimal digits after \\u";
    let v = ref 0 in
    for k = at to at + 3 do
      if not (Numlit.is_hex s.[k]) then fail k ("expected four hexadecimal digits after \\u, found " ^ what k);
      v := (!v * 16) + Numlit.digit s.[k]
    done;
    !v
  in
  let read_string () =
    let start = !i in
    incr i;
    let b = Buffer.create 32 in
    let rec go () =
      if !i >= n then fail start "this string is not closed";
      match s.[!i] with
      | '"' -> incr i
      | '\\' ->
        if !i + 1 >= n then fail start "this string is not closed";
        let put c = Buffer.add_char b c; i := !i + 2 in
        (match s.[!i + 1] with
        | ('"' | '\\' | '/') as c -> put c
        | 'b' -> put '\b'
        | 'f' -> put '\012'
        | 'n' -> put '\n'
        | 'r' -> put '\r'
        | 't' -> put '\t'
        | 'u' ->
          let u = hex4 (!i + 2) in
          let unpaired why = fail !i (Printf.sprintf "unpaired surrogate \\u%04X (%s)" u why) in
          if u >= 0xd800 && u <= 0xdbff then begin
            let why = "a high surrogate must be followed by a low one" in
            if not (!i + 7 < n && s.[!i + 6] = '\\' && s.[!i + 7] = 'u') then unpaired why;
            let lo = hex4 (!i + 8) in
            if lo < 0xdc00 || lo > 0xdfff then unpaired why;
            Cp.add b (0x10000 + ((u - 0xd800) lsl 10) + (lo - 0xdc00));
            i := !i + 12
          end
          else if u >= 0xdc00 && u <= 0xdfff then unpaired "a low surrogate without a high one"
          else begin Cp.add b u; i := !i + 6 end
        | _ ->
          let c = Uchar.utf_decode_uchar (String.get_utf_8_uchar s (!i + 1)) in
          fail !i ("invalid escape \\" ^ Cp.str (Uchar.to_int c)));
        go ()
      | c when c < ' ' ->
        fail !i (Printf.sprintf "the control character U+%04X must be escaped in a string" (Char.code c))
      | c -> Buffer.add_char b c; incr i; go ()
    in
    go ();
    Buffer.contents b
  in
  let read_number () =
    let digits () = let a = !i in while digit !i do incr i done; !i - a in
    let neg = is '-' in
    if neg then incr i;
    let int_start = !i in
    if is '0' then begin
      incr i;
      if digit !i then fail int_start "a number cannot start with 0 followed by digits"
    end
    else if digits () = 0 then fail !i ("expected a digit, found " ^ what !i);
    let int_part = String.sub s int_start (!i - int_start) in
    let frac =
      if is '.' then begin
        incr i;
        let a = !i in
        if digits () = 0 then fail !i ("expected a digit after '.', found " ^ what !i);
        String.sub s a (!i - a)
      end
      else ""
    in
    let exp =
      if is 'e' || is 'E' then begin
        incr i;
        let neg = is '-' in
        if neg || is '+' then incr i;
        let a = !i in
        let k = digits () in
        if k = 0 then fail !i ("expected a digit in the exponent, found " ^ what !i);
        (* more digits than any exponent Rana accepts: too large *)
        let e = if k > 9 then Numlit.max_exponent + 1 else int_of_string (String.sub s a k) in
        if neg then -e else e
      end
      else 0
    in
    let mant = int_part ^ frac in
    let e10 = exp - String.length frac in
    if Lexer.string_forall (( = ) '0') mant then of_ "Number" Num.zero
    else if abs exp > Numlit.max_exponent then raise Too_large
    else
      if String.length mant <= 18 && e10 = 0 then of_ "Number" (number mant e10 neg)
      else
        (* a long number is worked out when it is needed *)
        let prim = Prim ({ name = "#Json.num"; parity = 1; strict_args = 0; op = Json_num (mant, e10, neg) }, Rt.no_args) in
        con "Number" [| Coll.app1 { v = prim; m = 0 } Rt.unit_th |]
  in
  let literal word v =
    let m = String.length word in
    if !i + m <= n && String.sub s !i m = word then begin i := !i + m; v end
    else fail !i ("expected a value, found " ^ what !i)
  in
  let close o =
    if not o.is_object then of_ "Array" (Rt.list (List.rev_map snd o.items))
    else begin
      (* the last value of a key wins *)
      let last = Hashtbl.create 16 in
      List.iter (fun (k, v) -> if not (Hashtbl.mem last k) then Hashtbl.replace last k v) o.items;
      let l = Hashtbl.fold (fun k v l -> (k, v) :: l) last [] in
      let l = List.sort (fun (a, _) (b, _) -> String.compare a b) l in
      of_ "Object" (Tree (Coll.of_sorted (List.map (fun (k, v) -> ({ v = Text k; m = 0 }, { v; m = 0 })) l)))
    end
  in
  let key_and_colon o =
    skip_ws ();
    if not (is '"') then fail !i ("expected a key (a string), found " ^ what !i);
    o.key <- read_string ();
    skip_ws ();
    if is ':' then incr i else fail !i ("expected ':', found " ^ what !i)
  in
  let rec value stack =
    skip_ws ();
    if !i >= n then fail !i "expected a value, found the end of the input";
    let opened is_object c empty =
      incr i;
      skip_ws ();
      if is c then begin incr i; finished empty stack end
      else begin
        let o = { is_object; key = ""; items = [] } in
        if is_object then key_and_colon o;
        value (o :: stack)
      end
    in
    match s.[!i] with
    | '{' -> opened true '}' (of_ "Object" (Tree Leaf))
    | '[' -> opened false ']' (of_ "Array" !Rt.nil)
    | '"' -> finished (of_ "String" (Text (read_string ()))) stack
    | 't' -> finished (literal "true" (of_ "Bool" !Rt.true_)) stack
    | 'f' -> finished (literal "false" (of_ "Bool" !Rt.false_)) stack
    | 'n' -> finished (literal "null" (con "Null" [||])) stack
    | '-' | '0' .. '9' -> finished (read_number ()) stack
    | _ -> fail !i ("expected a value, found " ^ what !i)
  (* a finished value goes into the containers it closes *)
  and finished v = function
    | [] ->
      skip_ws ();
      if !i < n then fail !i ("unexpected " ^ what !i ^ " after the value");
      v
    | o :: rest as stack ->
      o.items <- (o.key, v) :: o.items;
      skip_ws ();
      let c = if o.is_object then '}' else ']' in
      if is ',' then begin
        incr i;
        if o.is_object then key_and_colon o;
        value stack
      end
      else if is c then begin incr i; finished (close o) rest end
      else fail !i (Printf.sprintf "expected ',' or '%c', found %s" c (what !i))
  in
  match value [] with
  | v -> Rt.ok v
  | exception Bad m -> Rt.err_v (Rt.con "InvalidJson" [ Text m ])
  | exception Too_large -> Rt.err_v (Rt.con "OutOfRange" [])

(* ---- numbers ---- *)

let strip_zeros d =
  let k = ref (String.length d) in
  while !k > 0 && d.[!k - 1] = '0' do decr k done;
  String.sub d 0 !k

(* v = 0.D x 10^e as JavaScript writes numbers: plain from 1e-6 up to 1e21, else with an exponent *)
let place neg d e =
  let k = String.length d in
  let zeros n = String.make n '0' in
  let plain () =
    if e <= 0 then "0." ^ zeros (-e) ^ d
    else if k <= e then d ^ zeros (e - k)
    else String.sub d 0 e ^ "." ^ String.sub d e (k - e)
  in
  let body =
    if -6 < e && e <= 21 then plain ()
    else if abs (e - 1) > Numlit.max_exponent then plain ()
    else (if k = 1 then d else String.sub d 0 1 ^ "." ^ String.sub d 1 (k - 1)) ^ "e" ^ string_of_int (e - 1)
  in
  if neg then "-" ^ body else body

(* exactly when it has a finite decimal expansion, else rounded to 17 significant digits (half to even) *)
let number_text q =
  let d = Num.den q in
  if Big.is_one d then Big.show (Num.num q)
  else begin
    let neg = Num.sign q < 0 in
    let n = Big.abs (Num.num q) in
    let a, b, r = Num.factor25 d in
    if Big.is_one r then begin
      let scaled = if a >= b then Big.mul n (Big.pow (Big.of_int 5) (a - b)) else Big.shift_left n (b - a) in
      let digits = Big.show scaled in
      place neg (strip_zeros digits) (String.length digits - max a b)
    end
    else begin
      let scaled s = if s >= 0 then (Big.mul n (Big.pow10 s), d) else (n, Big.mul d (Big.pow10 (-s))) in
      let rec find s =
        let x, y = scaled s in
        let q = Big.quot x y in
        if Big.compare q (Big.pow10 16) < 0 then find (s + 1)
        else if Big.compare q (Big.pow10 17) >= 0 then find (s - 1)
        else (s, x, y)
      in
      let s, x, y = find (16 - (String.length (Big.show n) - String.length (Big.show d))) in
      let m, rem = Big.quot_rem x y in
      let c = Big.compare (Big.mul rem Big.two) y in
      let m = if c > 0 || (c = 0 && not (Num.big_even m)) then Big.add m Big.one else m in
      let digits = Big.show m in
      place neg (strip_zeros digits) (String.length digits - s)
    end
  end

(* the shortest decimal that reads back as the same Float; NaN and the infinities are Null *)
let of_float f =
  if Float.is_nan f || Float.abs f = Float.infinity then
    con "Null" [||]
  else if f = 0. then of_ "Number" Num.zero
  else
    let digits, exp = Float_text.digits_exp (Float.abs f) in
    let e10 = exp - (String.length digits - 1) in
    let m = Big.parse digits in
    let v = if e10 >= 0 then Num.of_big (Big.mul m (Big.pow10 e10)) else Num.make m (Big.pow10 (-e10)) in
    of_ "Number" (if f < 0. then Num.neg v else v)

(* ---- writing ---- *)

let quote b s =
  Buffer.add_char b '"';
  String.iter
    (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | '\b' -> Buffer.add_string b "\\b"
      | '\012' -> Buffer.add_string b "\\f"
      | c when c < ' ' -> Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"'

type work = Write of thunk * int | Put of string

let write v pretty =
  let b = Buffer.create 256 in
  let nl depth = if pretty then "\n" ^ String.make (2 * depth) ' ' else "" in
  let steps = ref 0 in
  let rec run = function
    | [] -> ()
    | Put s :: r -> Buffer.add_string b s; run r
    | Write (t, depth) :: r ->
      Rt.check_len (2 * Buffer.length b);
      incr steps;
      if !steps land 0xfff = 0 then Rt.check_memory ();
      let inside opening closing entries =
        if entries = [] then begin Buffer.add_string b (opening ^ closing); run r end
        else begin
          Buffer.add_string b opening;
          let tail = Put (nl depth ^ closing) :: r in
          run
            (List.fold_right
               (fun (first, prefix, t) l ->
                 Put ((if first then "" else ",") ^ nl (depth + 1) ^ prefix) :: Write (t, depth + 1) :: l)
               entries tail)
        end
      in
      (match Eval.force t with
      | Con (c, fs) -> (
        let is n = c.cname = n || String.ends_with ~suffix:("." ^ n) c.cname in
        let field () = Eval.force fs.(0) in
        if is "Null" then begin Buffer.add_string b "null"; run r end
        else if is "Array" then
          inside "[" "]" (List.mapi (fun i t -> (i = 0, "", t)) (Eval.items fs.(0)))
        else
          match field () with
          | Con (i, _) -> Buffer.add_string b (if i.tag = 0 then "true" else "false"); run r
          | (Int _ | Rat _) as q -> Buffer.add_string b (number_text q); run r
          | Text s -> quote b s; run r
          | Tree t ->
            let entry i (k, v) =
              let kb = Buffer.create 16 in
              (match Eval.force k with Text s -> quote kb s | _ -> ());
              Buffer.add_string kb (if pretty then ": " else ":");
              (i = 0, Buffer.contents kb, v)
            in
            inside "{" "}" (List.mapi entry (Coll.to_list t))
          | _ -> Diag.internal "Json.write")
      | _ -> Diag.internal "Json.write")
  in
  run [ Write ({ v; m = 0 }, 0) ];
  Buffer.contents b
