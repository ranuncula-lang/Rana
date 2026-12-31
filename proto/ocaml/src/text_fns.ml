(* Bodies of the Text.* built-ins (reference "List of built-in functions"). Lengths and positions are counted in
   graphemes; a match counts only if both its ends are grapheme boundaries. Texts are UTF-8. *)
let is_space c = c = ' ' || c = '\t' || c = '\n' || c = '\r'

(* the first place of p in s at or after from, or -1 *)
let find p s from =
  let n = String.length s and m = String.length p in
  let rec same i j = j = m || (String.unsafe_get s (i + j) = String.unsafe_get p j && same i (j + 1)) in
  let rec go i = if i + m > n then -1 else if same i 0 then i else go (i + 1) in
  go from

(* split at every match of sep, wherever it is *)
let split_bytes sep s =
  let rec go from acc =
    let i = find sep s from in
    if i < 0 then List.rev (String.sub s from (String.length s - from) :: acc)
    else go (i + String.length sep) (String.sub s from (i - from) :: acc)
  in
  go 0 []

(* the number of graphemes before each byte that starts one (or the end), -1 elsewhere *)
let boundary_index s =
  let a = Array.make (String.length s + 1) (-1) in
  Array.iteri (fun k b -> a.(b) <- k) (Grapheme.bounds s);
  a.(0) <- 0;
  a

let rec find_bounded idx p s from =
  let i = find p s from in
  if i < 0 then -1 else if idx.(i) >= 0 && idx.(i + String.length p) >= 0 then i else find_bounded idx p s (i + 1)

let graphemes s = Array.to_list (Grapheme.clusters s)

let split sep s =
  if s = "" then [ "" ]
  else if sep = "" then graphemes s
  else begin
    let idx = boundary_index s in
    let rec go from acc =
      let i = find_bounded idx sep s from in
      if i < 0 then List.rev (String.sub s from (String.length s - from) :: acc)
      else go (i + String.length sep) (String.sub s from (i - from) :: acc)
    in
    go 0 []
  end

let lines s =
  let rec go = function
    | [] | [ "" ] -> []
    | [ x ] -> [ x ]
    | x :: r ->
      let n = String.length x in
      (if n > 0 && x.[n - 1] = '\r' then String.sub x 0 (n - 1) else x) :: go r
  in
  go (String.split_on_char '\n' s)

let words s =
  let n = String.length s in
  let rec go i start acc =
    if i = n then List.rev (if start < i then String.sub s start (i - start) :: acc else acc)
    else if is_space s.[i] then go (i + 1) (i + 1) (if start < i then String.sub s start (i - start) :: acc else acc)
    else go (i + 1) start acc
  in
  go 0 0 []

let trim_start s =
  let n = String.length s in
  let i = ref 0 in
  while !i < n && is_space s.[!i] do incr i done;
  String.sub s !i (n - !i)

let trim_end s =
  let j = ref (String.length s) in
  while !j > 0 && is_space s.[!j - 1] do decr j done;
  String.sub s 0 !j

let lookup tbl cp =
  let tbl = Lazy.force tbl in
  let rec go lo hi =
    if lo >= hi then cp
    else
      let m = (lo + hi) / 2 in
      let k = tbl.(2 * m) in
      if k = cp then tbl.((2 * m) + 1) else if k < cp then go (m + 1) hi else go lo m
  in
  go 0 (Array.length tbl / 2)

let map_cps tbl s =
  let b = Buffer.create (String.length s) in
  Cp.iter (fun c -> Cp.add b (lookup tbl c)) s;
  Buffer.contents b

let upper = map_cps Unicode_data.upper_map
let lower = map_cps Unicode_data.lower_map
let starts_with p s = String.starts_with ~prefix:p s && (p = "" || (boundary_index s).(String.length p) >= 0)
let ends_with p s =
  String.ends_with ~suffix:p s && (p = "" || (boundary_index s).(String.length s - String.length p) >= 0)

let index_of p s =
  if p = "" then Some 0
  else if find p s 0 < 0 then None
  else
    let idx = boundary_index s in
    match find_bounded idx p s 0 with -1 -> None | i -> Some idx.(i)

let contains p s = index_of p s <> None
let reverse s = String.concat "" (List.rev (graphemes s))
let nth s i =
  let c = Grapheme.clusters s in
  if i >= 0 && i < Array.length c then Some c.(i) else None

let slice s a z =
  let b = Grapheme.bounds s in
  if 0 <= a && a <= z && z <= Array.length b - 1 then Some (String.sub s b.(a) (b.(z) - b.(a))) else None

let padding w fill s =
  let len = Grapheme.length s in
  if len >= w || fill = "" then ""
  else begin
    let gs = Grapheme.clusters fill in
    let b = Buffer.create 64 in
    for i = 0 to w - len - 1 do Buffer.add_string b gs.(i mod Array.length gs) done;
    Buffer.contents b
  end

let pad_start w fill s = padding w fill s ^ s
let pad_end w fill s = s ^ padding w fill s

(* the inspect form of Text: quotes, escapes, invisible characters as \u{..} *)
let quote s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  Cp.iter
    (fun c ->
      match c with
      | 0x22 -> Buffer.add_string b "\\\""
      | 0x5c -> Buffer.add_string b "\\\\"
      | 0x0a -> Buffer.add_string b "\\n"
      | 0x09 -> Buffer.add_string b "\\t"
      | 0x0d -> Buffer.add_string b "\\r"
      | 0x20 | 0x200d | 0xfe0f -> Cp.add b c
      | _ when c > 0x20 && c < 0x7f -> Buffer.add_char b (Char.unsafe_chr c)
      | _ when c >= 0xe0020 && c <= 0xe007f -> Cp.add b c
      | _ when c < 0x20 || c <= 0x9f || Grapheme.in_ranges Unicode_data.invisible c ->
        Buffer.add_string b (Printf.sprintf "\\u{%X}" c)
      | _ -> Cp.add b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let openers = [ "("; "["; "{"; "%{"; "#record("; "#copy("; "#re(" ]

(* whether the text reads as one atom (the bracket rule of reference "inspect format") *)
let is_one_atom s =
  let n = String.length s in
  let lex_check () =
    match Lexer.tokenize ~check_names:false (Source.make "inspect" s) with
    | exception Diag.Error _ -> false
    | ts -> (
      let m = Array.length ts in
      match ts.(0).Lexer.tok with
      | Name _ | NumT _ | FloatT _ | Str _ | Interp _ -> m = 2
      | Sym o when o <> "{" && List.mem o openers ->
        let depth = ref 0 and close = ref (-1) in
        Array.iteri
          (fun j (t : Lexer.token) ->
            match t.tok with
            | Sym x when List.mem x openers -> incr depth
            | Sym (")" | "]" | "}") ->
              decr depth;
              if !depth = 0 && !close < 0 then close := j
            | _ -> ())
          ts;
        !close = m - 2
      | _ -> false)
  in
  let rec in_string i closed =
    if i >= n then closed (-1)
    else if s.[i] = '\\' then if i + 1 < n && s.[i + 1] = '(' then lex_check () else in_string (i + 2) closed
    else if s.[i] = '"' then closed i
    else in_string (i + 1) closed
  in
  let rec brackets i depth =
    if depth = 0 || i >= n then depth = 0 && i = n
    else
      match s.[i] with
      | '"' -> in_string (i + 1) (fun j -> j >= 0 && brackets (j + 1) depth)
      | ';' ->
        let j = ref i in
        while !j < n && s.[!j] <> '\n' do incr j done;
        brackets !j depth
      | '(' | '[' | '{' -> brackets (i + 1) (depth + 1)
      | ')' | ']' | '}' -> brackets (i + 1) (depth - 1)
      | _ -> brackets (i + 1) depth
  in
  if n = 0 then false
  else
    match List.find_opt (fun o -> o <> "{" && String.starts_with ~prefix:o s) openers with
    | Some o -> brackets (String.length o) 1
    | None ->
      if s.[0] = '{' then false
      else if s.[0] = '"' then in_string 1 (fun j -> j = n - 1)
      else
        (* fast rejection: any whitespace or delimiter means more than one token *)
        Lexer.string_forall
          (fun c ->
            c > ' ' && match c with '(' | ')' | '[' | ']' | '{' | '}' | '"' | ';' | ',' | ':' -> false | _ -> true)
          s
        && lex_check ()

let show_field s = if s = "" || is_one_atom s then s else "(" ^ s ^ ")"
