(* a small JSON reader/writer for rana lsp. Kept in-house to avoid adding dependencies *)

type t = Null | Bool of bool | Int of int | Float of float | String of string | List of t list | Assoc of (string * t) list

exception Parse_error of string

let parse s =
  let n = String.length s in
  let i = ref 0 in
  let peek () = if !i < n then s.[!i] else '\000' in
  let rec ws () = if !i < n && (s.[!i] = ' ' || s.[!i] = '\t' || s.[!i] = '\n' || s.[!i] = '\r') then (incr i; ws ()) in
  let expect c = ws (); if peek () <> c then raise (Parse_error (Printf.sprintf "expected '%c' at %d" c !i)); incr i in
  let lit w v = if !i + String.length w <= n && String.sub s !i (String.length w) = w then (i := !i + String.length w; v) else raise (Parse_error "bad literal") in
  let hex4 () =
    if !i + 4 > n then raise (Parse_error "bad \\u");
    let v = int_of_string ("0x" ^ String.sub s !i 4) in
    i := !i + 4; v
  in
  let str () =
    expect '"';
    let b = Buffer.create 16 in
    let rec go () =
      if !i >= n then raise (Parse_error "unterminated string");
      let c = s.[!i] in
      incr i;
      if c = '"' then ()
      else if c = '\\' then begin
        let e = s.[!i] in
        incr i;
        (match e with
        | 'n' -> Buffer.add_char b '\n' | 't' -> Buffer.add_char b '\t' | 'r' -> Buffer.add_char b '\r'
        | 'b' -> Buffer.add_char b '\b' | 'f' -> Buffer.add_char b '\012'
        | 'u' ->
            let u = hex4 () in
            let u =
              if u >= 0xD800 && u < 0xDC00 && !i + 6 <= n && s.[!i] = '\\' && s.[!i + 1] = 'u' then (
                i := !i + 2;
                let l = hex4 () in
                0x10000 + ((u - 0xD800) lsl 10) + (l - 0xDC00))
              else u
            in
            Buffer.add_utf_8_uchar b (if Uchar.is_valid u then Uchar.of_int u else Uchar.rep)
        | c -> Buffer.add_char b c);
        go ()
      end
      else (Buffer.add_char b c; go ())
    in
    go ();
    Buffer.contents b
  in
  let rec value () =
    ws ();
    match peek () with
    | '{' ->
        incr i; ws ();
        if peek () = '}' then (incr i; Assoc [])
        else
          let rec fields acc =
            let k = str () in
            expect ':';
            let v = value () in
            ws ();
            match peek () with
            | ',' -> incr i; ws (); fields ((k, v) :: acc)
            | '}' -> incr i; Assoc (List.rev ((k, v) :: acc))
            | _ -> raise (Parse_error "expected , or }")
          in
          fields []
    | '[' ->
        incr i; ws ();
        if peek () = ']' then (incr i; List [])
        else
          let rec items acc =
            let v = value () in
            ws ();
            match peek () with
            | ',' -> incr i; items (v :: acc)
            | ']' -> incr i; List (List.rev (v :: acc))
            | _ -> raise (Parse_error "expected , or ]")
          in
          items []
    | '"' -> String (str ())
    | 't' -> lit "true" (Bool true)
    | 'f' -> lit "false" (Bool false)
    | 'n' -> lit "null" Null
    | _ ->
        let st = !i in
        while !i < n && (match s.[!i] with '0' .. '9' | '-' | '+' | '.' | 'e' | 'E' -> true | _ -> false) do incr i done;
        let w = String.sub s st (!i - st) in
        if w = "" then raise (Parse_error (Printf.sprintf "unexpected character at %d" st));
        (match int_of_string_opt w with Some v -> Int v | None -> (try Float (float_of_string w) with _ -> raise (Parse_error "bad number")))
  in
  let v = value () in
  ws ();
  if !i <> n then raise (Parse_error "trailing characters");
  v

let escape b s =
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c when Char.code c < 0x20 -> Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"'

let rec write b = function
  | Null -> Buffer.add_string b "null"
  | Bool v -> Buffer.add_string b (string_of_bool v)
  | Int v -> Buffer.add_string b (string_of_int v)
  | Float v -> Buffer.add_string b (Printf.sprintf "%.17g" v)
  | String s -> escape b (if String.is_valid_utf_8 s then s else Ranuncula.Errors.utf8_lossy s)
  | List l -> Buffer.add_char b '['; List.iteri (fun k v -> if k > 0 then Buffer.add_char b ','; write b v) l; Buffer.add_char b ']'
  | Assoc l ->
      Buffer.add_char b '{';
      List.iteri (fun k (n, v) -> if k > 0 then Buffer.add_char b ','; escape b n; Buffer.add_char b ':'; write b v) l;
      Buffer.add_char b '}'

let to_string v = let b = Buffer.create 256 in write b v; Buffer.contents b

(* accessors *)
let member k = function Assoc l -> (match List.assoc_opt k l with Some v -> v | None -> Null) | _ -> Null
let to_string_opt = function String s -> Some s | _ -> None
let to_int_opt = function Int v -> Some v | Float f -> Some (int_of_float f) | _ -> None
let path v ks = List.fold_left (fun v k -> member k v) v ks
