(* JSON for the messages of `rana lsp`. Strings are UTF-8. *)
type t = Null | Bool of bool | Int of int | Real of float | Str of string | Arr of t list | Obj of (string * t) list

exception Parse_error of string

let member k = function Obj l -> Option.value (List.assoc_opt k l) ~default:Null | _ -> Null
let path ks v = List.fold_left (fun v k -> member k v) v ks
let str = function Str s -> Some s | _ -> None
let list = function Arr l -> l | _ -> []

let int = function
  | Int n -> Some n
  | Real f when Float.abs f < 1e9 -> Some (int_of_float f)
  | _ -> None

(* s is valid UTF-8 *)
let parse s =
  let n = String.length s in
  let i = ref 0 in
  let fail fmt = Printf.ksprintf (fun m -> raise (Parse_error m)) fmt in
  let peek () = if !i < n then s.[!i] else '\000' in
  let rec ws () = match peek () with ' ' | '\t' | '\n' | '\r' -> incr i; ws () | _ -> () in
  let expect c = ws (); if peek () <> c || !i >= n then fail "expected '%c' at %d" c !i; incr i in
  let word w v =
    let l = String.length w in
    if !i + l <= n && String.sub s !i l = w then (i := !i + l; v) else fail "bad literal"
  in
  let hex4 () =
    if !i + 4 > n then fail "bad \\u";
    let digit v c =
      (v * 16)
      + match c with
        | '0' .. '9' -> Char.code c - 48
        | 'a' .. 'f' -> Char.code c - 87
        | 'A' .. 'F' -> Char.code c - 55
        | _ -> fail "bad \\u"
    in
    let v = String.fold_left digit 0 (String.sub s !i 4) in
    i := !i + 4;
    v
  in
  let string () =
    expect '"';
    let b = Buffer.create 64 in
    let rec go () =
      if !i >= n then fail "unterminated string";
      let c = s.[!i] in
      incr i;
      match c with
      | '"' -> Buffer.contents b
      | '\\' ->
        if !i >= n then fail "unterminated string";
        let e = s.[!i] in
        incr i;
        (match e with
         | 'n' -> Buffer.add_char b '\n'
         | 't' -> Buffer.add_char b '\t'
         | 'r' -> Buffer.add_char b '\r'
         | 'b' -> Buffer.add_char b '\b'
         | 'f' -> Buffer.add_char b '\012'
         | 'u' ->
           let u = hex4 () in
           let u =
             if u >= 0xd800 && u < 0xdc00 && !i + 6 <= n && s.[!i] = '\\' && s.[!i + 1] = 'u' then begin
               let start = !i in
               i := !i + 2;
               let low = hex4 () in
               if low >= 0xdc00 && low < 0xe000 then 0x10000 + ((u - 0xd800) lsl 10) + (low - 0xdc00)
               else (i := start; u)
             end
             else u
           in
           Cp.add b (if Uchar.is_valid u then u else 0xfffd)
         | c -> Buffer.add_char b c);
        go ()
      | c -> Buffer.add_char b c; go ()
    in
    go ()
  in
  (* the items up to the closing bracket; the opening one is next *)
  let items close item =
    incr i;
    ws ();
    if !i < n && peek () = close then (incr i; [])
    else
      let rec go acc =
        let acc = item () :: acc in
        ws ();
        if !i < n && peek () = ',' then (incr i; go acc)
        else if !i < n && peek () = close then (incr i; List.rev acc)
        else fail "expected , or %c" close
      in
      go []
  in
  let rec value () =
    ws ();
    match peek () with
    | '{' -> Obj (items '}' (fun () -> let k = string () in expect ':'; let v = value () in (k, v)))
    | '[' -> Arr (items ']' value)
    | '"' -> Str (string ())
    | 't' -> word "true" (Bool true)
    | 'f' -> word "false" (Bool false)
    | 'n' -> word "null" Null
    | _ -> (
      let start = !i in
      while !i < n && String.contains "0123456789-+.eE" s.[!i] do incr i done;
      let w = String.sub s start (!i - start) in
      if w = "" then fail "unexpected character at %d" start;
      match int_of_string_opt w with
      | Some v -> Int v
      | None -> ( match float_of_string_opt w with Some f -> Real f | None -> fail "bad number"))
  in
  let v = value () in
  ws ();
  if !i <> n then fail "trailing characters";
  v

let to_string v =
  let b = Buffer.create 256 in
  let string s =
    Buffer.add_char b '"';
    String.iter
      (function
        | '"' -> Buffer.add_string b "\\\""
        | '\\' -> Buffer.add_string b "\\\\"
        | '\n' -> Buffer.add_string b "\\n"
        | '\r' -> Buffer.add_string b "\\r"
        | '\t' -> Buffer.add_string b "\\t"
        | c when c < ' ' -> Printf.bprintf b "\\u%04x" (Char.code c)
        | c -> Buffer.add_char b c)
      s;
    Buffer.add_char b '"'
  in
  let seq f = List.iteri (fun k x -> if k > 0 then Buffer.add_char b ','; f x) in
  let rec go = function
    | Null -> Buffer.add_string b "null"
    | Bool x -> Buffer.add_string b (string_of_bool x)
    | Int n -> Buffer.add_string b (string_of_int n)
    | Real f -> Printf.bprintf b "%.17g" f
    | Str s -> string s
    | Arr l -> Buffer.add_char b '['; seq go l; Buffer.add_char b ']'
    | Obj l ->
      Buffer.add_char b '{';
      seq (fun (k, x) -> string k; Buffer.add_char b ':'; go x) l;
      Buffer.add_char b '}'
  in
  go v;
  Buffer.contents b
