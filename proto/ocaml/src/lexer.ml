(* Lexical analysis (reference "Lexical rules" and "Separating items"). *)
open Source

type tok =
  | Name of string           (* lowercase, uppercase, symbol and full names; `_` alone *)
  | Kw of string
  | Sym of string            (* \ . -> <- | .. ..= @ : ! ( ) { } [ ] %{ #record( #copy( #re( *)
  | NumT of Value.value
  | FloatT of float
  | Str of string
  | Interp of part list
  | Comma
  | Eof

and part = PText of string | PCode of token array * int (* tokens of the code and the offset of `\(` *)
and token = { tok : tok; pos : pos; line_start : bool; stop : int }

let keywords =
  [ "type"; "alias"; "case"; "if"; "where"; "has"; "derive"; "deprecated"; "do"; "project"; "extern"; "effect";
    "handle"; "resume" ]

let is_keyword w = List.mem w keywords
let err p code msg = Diag.syntax p code msg
let is_space c = c = 32 || c = 9 || c = 10 || c = 13

let unicode_space c =
  c = 0x0b || c = 0x0c || c = 0x85 || c = 0xa0 || c = 0x1680
  || (c >= 0x2000 && c <= 0x200a)
  || c = 0x2028 || c = 0x2029 || c = 0x202f || c = 0x205f || c = 0x3000

let is_invisible c = if c < 0x80 then c <= 0x20 || c = 0x7f else Grapheme.in_ranges Unicode_data.invisible c
let is_tag c = c >= 0xe0020 && c <= 0xe007e

(* offset and code point of a disallowed invisible character in cps(a until b); only parts of emoji sequences are
   allowed *)
let invisible_in cps a b =
  let cp k = if k >= a && k < b then cps.(k) else -1 in
  let ext c = c >= 0 && Grapheme.is_ext_pict c in
  let allowed k =
    let c = cp k in
    if c = 0x200d then begin
      let p = cp (k - 1) in
      let p = if p = 0xfe0f || (p >= 0x1f3fb && p <= 0x1f3ff) then cp (k - 2) else p in
      ext p && ext (cp (k + 1))
    end
    else if c = 0xfe0f then ext (cp (k - 1))
    else if is_tag c || c = 0xe007f then begin
      let j = ref (k - 1) in
      while !j >= a && is_tag (cp !j) do decr j done;
      cp !j = 0x1f3f4
    end
    else false
  in
  let rec go k =
    if k >= b then None
    else
      let c = cps.(k) in
      if (c <= 0x20 || c >= 0x7f) && is_invisible c && not (allowed k) then Some (k, c) else go (k + 1)
  in
  go a

let removed_sugars =
  [ ("#ns", "Name: { }"); ("#sum", "type"); ("#case", "case"); ("#list", "[ ]"); ("#array", "Array.of [ ]");
    ("#map", "%{ }"); ("#set", "Set.of [ ]"); ("#bytes", "Bytes.of [ ]"); ("#fmt", "\"... \\(x) ...\"");
    ("#pipe", "|>"); ("#pipef", "|>"); ("#then", "do { }"); ("#io", "do { }"); ("#as", "Alias: Full.Name");
    ("#new", "#record( )"); ("#derive", "a `derive` line"); ("#deprecated", "a `deprecated` line");
    ("#extern", "extern"); ("#project", "project { }") ]

(* where reading starts: after a BOM and a `#!` line *)
let start_offset cps =
  let n = Array.length cps in
  let b = if n > 0 && cps.(0) = 0xfeff then 1 else 0 in
  if n >= b + 2 && cps.(b) = 35 && cps.(b + 1) = 33 then begin
    let k = ref b in
    while !k < n && cps.(!k) <> 10 do incr k done;
    !k
  end
  else b

let is_delim c =
  match c with
  | 32 | 9 | 10 | 13 | 40 | 41 | 91 | 93 | 123 | 125 | 34 | 59 | 44 | 58 | 92 | 64 -> true
  | _ -> unicode_space c

let tok_text = function
  | Name s | Kw s | Sym s -> s
  | NumT q -> Num.show q
  | FloatT f -> Float_text.repr f
  | Str _ | Interp _ -> "string"
  | Comma -> ","
  | Eof -> "end of input"

(* the first character of a name segment that the reference does not allow there *)
let bad_name_char seg =
  let cps = Cp.array seg in
  let n = Array.length cps in
  let sym c = c < 128 && String.contains "!$%&*+-/<=>?^|~" (Char.chr c) in
  let letter c = (c >= 97 && c <= 122) || (c >= 65 && c <= 90) in
  let digit c = c >= 48 && c <= 57 in
  let find a ok =
    let rec go k = if k >= n then None else if ok cps.(k) then go (k + 1) else Some k in
    go a
  in
  if n = 0 then None
  else begin
    let b = if cps.(0) = 95 then 1 else 0 in
    if b = n then None
    else begin
      let c0 = cps.(b) in
      if b = 0 && sym c0 then find 0 sym
      else if c0 >= 65 && c0 <= 90 then find (b + 1) (fun c -> letter c || digit c || c = 95)
      else if (c0 >= 97 && c0 <= 122) || c0 >= 0x80 then
        find (b + 1) (fun c -> letter c || digit c || c = 45 || c = 63 || c = 95 || c >= 0x80)
      else Some b
    end
  end

let string_forall f s = let r = ref true in String.iter (fun c -> if not (f c) then r := false) s; !r
let malformed_escape = "invalid escape sequence (allowed: \\n \\t \\r \\\" \\\\ \\u{XXXX}, and \\( for an interpolation)"
let lone_cr = "a carriage return (U+000D) must be followed by a line feed (whitespace is only space, tab and line break)"
let unclosed_code = "unclosed `\\(` in a string (write a literal `\\(` as `\\\\(`)"

(* internal: names starting with # and %n are allowed (the prelude); check_names = false: names are not checked
   against the characters the reference allows *)
type cfg = { src : Source.t; internal : bool; check_names : bool }

(* lex from start; with interp, stop at the `)` that closes the `\(` and return its offset *)
let rec lex cfg ~interp start : token array * int =
  let t = cfg.src.cps in
  let n = Array.length t in
  let at off = { src = cfg.src; off } in
  let toks = ref [] in
  let stack = ref [ not interp ] in (* true: a block, where `,` ends an item *)
  let line_has_tok = ref false in
  let push tok off stop =
    toks := { tok; pos = at off; line_start = not !line_has_tok; stop } :: !toks;
    line_has_tok := true
  in
  let open_ brace = stack := brace :: !stack in
  let close () = match !stack with _ :: (_ :: _ as r) -> stack := r | _ -> () in
  let rec word w off =
    let len = Array.length w in
    let s = Cp.slice w 0 len in
    let sub a = Array.sub w a (len - a) in
    let first k = Array.sub w 0 k in
    let ch k = if k < len then w.(k) else 0 in
    let digit_at k = k < len && w.(k) >= 48 && w.(k) <= 57 in
    let dot =
      let rec go k = if k >= len then -1 else if w.(k) = 46 then k else go (k + 1) in
      go 0
    in
    let c0 = ch 0 in
    let numeric = digit_at 0 || (c0 = 45 && digit_at 1) in
    if s = "->" || s = "<-" || s = "|" || s = ".." || s = "..=" || s = "." then push (Sym s) off (off + len)
    else if len > 3 && String.starts_with ~prefix:"..=" s then (push (Sym "..=") off (off + 3); word (sub 3) (off + 3))
    else if len > 2 && String.starts_with ~prefix:".." s then (push (Sym "..") off (off + 2); word (sub 2) (off + 2))
    else if numeric && dot >= 0 && ch (dot + 1) = 46 then (word (first dot) off; word (sub dot) (off + dot))
    else if w.(len - 1) = 46 && len > 1 && c0 <> 35 && not (digit_at 0 || c0 = 45) then begin
      word (first (len - 1)) off;
      push (Sym ".") (off + len - 1) (off + len)
    end
    else if c0 = 46 then (push (Sym ".") off (off + 1); word (sub 1) (off + 1))
    else if c0 = 33 && (len = 1 || not (ch 1 < 128 && ch 1 > 0 && String.contains "+-*/=<>!&|^%~?." (Char.chr (ch 1)))) then begin
      push (Sym "!") off (off + 1);
      if len > 1 then word (sub 1) (off + 1)
    end
    else if (not (digit_at 0)) && c0 <> 45 && c0 <> 35 && dot >= 0 && not (Syntax.upper_start s) then begin
      word (first dot) off;
      word (sub dot) (off + dot)
    end
    else if len > 1 && c0 = 126 then (push (Name "~") off (off + 1); word (sub 1) (off + 1))
    else if digit_at 0
            && (match String.split_on_char '.' s with
                | [ _; _; _ ] as l -> List.for_all (fun x -> x <> "" && string_forall Numlit.is_dec x) l
                | _ -> false)
    then push (Name s) off (off + len)
    else if numeric then begin
      let p = at off in
      match Numlit.parse s with
      | N q -> push (NumT q) off (off + len)
      | F f -> push (FloatT f) off (off + len)
      | Zero_denominator -> err p "E0106" (Printf.sprintf "number literal `%s`: the denominator of the fraction is 0" s)
      | Too_big ->
        err p "E0107"
          (Printf.sprintf
             "implementation limit: the exponent of the number literal `%s` is too large (the exponent of a Num literal must be at most %d in absolute value)"
             s Numlit.max_exponent)
      | Bad -> err p "E0108" (Printf.sprintf "malformed number literal `%s`" s)
    end
    else if is_keyword s then push (Kw s) off (off + len)
    else begin
      let p = at off in
      (match invisible_in w 0 len with
       | Some (k, c) ->
         err (at (off + k)) "E0101" (Printf.sprintf "the invisible character U+%04X cannot be used in an identifier" c)
       | None -> ());
      if s = ">>" then
        err p "E0127" "`>>` is not part of Ranuncula 0.16: write `|>` or a lambda (`f >> g` is `\\x. x |> f |> g`)";
      if c0 = 37 && not cfg.internal then
        err p "E0114"
          (Printf.sprintf "`%s`: positional references `%%n` are not part of Ranuncula 0.16 (name the parameters)" s);
      if c0 = 35 && not cfg.internal then begin
        match List.assoc_opt s removed_sugars with
        | Some repl -> err p "E0110" (Printf.sprintf "`%s` is not part of Ranuncula 0.16 (use %s)" s repl)
        | None -> err p "E0111" (Printf.sprintf "`%s`: `#` can only start `#record(`, `#copy(` and `#re(`" s)
      end;
      let segs = if dot < 0 then [ s ] else String.split_on_char '.' s in
      if dot >= 0 && c0 <> 35 && List.mem "" segs then
        err p "E0112" (Printf.sprintf "malformed full name `%s` (write names joined by single `.`)" s);
      if cfg.check_names && c0 <> 35 && c0 <> 37 then
        ignore
          (List.fold_left
             (fun o seg ->
               (match bad_name_char seg with
                | Some k ->
                  let c = (Cp.array seg).(k) in
                  err (at (off + o + k)) "E0129"
                    (Printf.sprintf
                       "`%s`: the character `%s` cannot be used in this name (a lower-case name has letters, digits, `-`, `?` and `_`; an upper-case name letters and digits; a symbol name only symbol characters)"
                       seg (Cp.str c))
                | None -> ());
               o + Cp.length seg + 1)
             0 segs);
      if c0 <> 35 then
        ignore
          (List.fold_left
             (fun o seg ->
               let u = if String.starts_with ~prefix:"_" seg then 1 else 0 in
               if String.length seg > u && Syntax.upper seg.[u] then begin
                 match String.index_from_opt seg u '_' with
                 | Some k ->
                   err (at (off + o + k)) "E0128"
                     (Printf.sprintf
                        "`%s`: `_` can be used inside lower-case names only (write upper-case names in CamelCase)" seg)
                 | None -> ()
               end;
               o + Cp.length seg + 1)
             0 segs);
      push (Name s) off (off + len)
    end
  in
  let finished = ref (-1) in
  let i = ref start in
  while !finished < 0 && !i < n do
    let c = t.(!i) in
    if c = 10 then (line_has_tok := false; incr i)
    else if c = 13 && not (!i + 1 < n && t.(!i + 1) = 10) then err (at !i) "E0120" lone_cr
    else if is_space c then incr i
    else if c = 44 then begin
      if List.hd !stack then push Comma !i (!i + 1)
      else
        err (at !i) "E0117"
          "`,` cannot be used inside brackets (separate elements with spaces, and wrap applications in parentheses)";
      incr i
    end
    else if unicode_space c then
      err (at !i) "E0105"
        (Printf.sprintf "U+%04X cannot be used as whitespace (whitespace is only space, tab and line break)" c)
    else if c = 59 then while !i < n && t.(!i) <> 10 do incr i done
    else if c = 34 then begin
      let j, tok = read_string cfg !i in
      push tok !i j;
      i := j
    end
    else if c = 40 || c = 91 then (push (Sym (Cp.str c)) !i (!i + 1); open_ false; incr i)
    else if c = 123 then (push (Sym "{") !i (!i + 1); open_ true; incr i)
    else if c = 41 && interp && List.compare_length_with !stack 1 = 0 then finished := !i
    else if c = 41 || c = 93 || c = 125 then (push (Sym (Cp.str c)) !i (!i + 1); close (); incr i)
    else if c = 58 || c = 92 || c = 64 then (push (Sym (Cp.str c)) !i (!i + 1); incr i)
    else begin
      let j = ref !i in
      while !j < n && not (is_delim t.(!j)) do incr j done;
      let j = !j in
      let w = Array.sub t !i (j - !i) in
      let ws = Cp.slice w 0 (Array.length w) in
      if ws = "%" && j < n && t.(j) = 123 then (push (Sym "%{") !i (j + 1); open_ false; i := j + 1)
      else if (ws = "#record" || ws = "#copy" || ws = "#re") && j < n && t.(j) = 40 then begin
        push (Sym (ws ^ "(")) !i (j + 1);
        open_ false;
        i := j + 1
      end
      else (word w !i; i := j)
    end
  done;
  if interp && !finished < 0 then err (at (start - 2)) "E0122" unclosed_code;
  if interp && !toks = [] then err (at (start - 2)) "E0121" "`\\()` in a string is empty (write an expression inside)";
  let stop = if !finished >= 0 then !finished else n in
  push Eof stop stop;
  (Array.of_list (List.rev !toks), stop)

and read_string cfg start : int * tok =
  let t = cfg.src.cps in
  let n = Array.length t in
  let at off = { src = cfg.src; off } in
  let b = Buffer.create 32 in
  let parts = ref [] in
  let flush () = if Buffer.length b > 0 then (parts := PText (Buffer.contents b) :: !parts; Buffer.clear b) in
  let rec go i =
    if i >= n then err (at start) "E0102" "unterminated string literal";
    let c = t.(i) in
    let next = if i + 1 < n then t.(i + 1) else -1 in
    if c = 34 then i + 1
    else if c = 92 && next = 40 then begin
      flush ();
      let toks, close =
        try lex cfg ~interp:true (i + 2)
        with Diag.Error { code = "E0102"; _ } -> err (at i) "E0122" unclosed_code
      in
      parts := PCode (toks, i) :: !parts;
      go (close + 1)
    end
    else if c = 92 then begin
      let bad () = err (at i) "E0103" malformed_escape in
      let ch c = Buffer.add_char b c; go (i + 2) in
      match next with
      | 110 -> ch '\n'
      | 116 -> ch '\t'
      | 114 -> ch '\r'
      | 34 -> ch '"'
      | 92 -> ch '\\'
      | 117 when i + 2 < n && t.(i + 2) = 123 ->
        let k = ref (i + 3) in
        while !k < n && t.(!k) <> 125 do incr k done;
        let k = !k in
        if k >= n || k - (i + 3) < 1 || k - (i + 3) > 6 then bad ();
        let hex = Cp.slice t (i + 3) k in
        if not (string_forall Numlit.is_hex hex) then bad ();
        let cp = int_of_string ("0x" ^ hex) in
        if cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) then bad ();
        Cp.add b cp;
        go (k + 1)
      | _ -> bad ()
    end
    else if c = 13 && next = 10 then (Buffer.add_char b '\n'; go (i + 2))
    else if c = 13 then err (at i) "E0120" lone_cr
    else (Cp.add b c; go (i + 1))
  in
  let stop = go (start + 1) in
  flush ();
  let parts = List.rev !parts in
  if List.for_all (function PText _ -> true | _ -> false) parts then
    (stop, Str (String.concat "" (List.map (function PText s -> s | _ -> "") parts)))
  else (stop, Interp parts)

let tokenize ?(internal = false) ?(check_names = true) (src : Source.t) : token array =
  fst (lex { src; internal; check_names } ~interp:false (start_offset src.cps))

(* the end of the string literal that starts at an offset *)
let string_end src start = fst (read_string { src; internal = false; check_names = true } start)
