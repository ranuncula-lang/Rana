(* Splitting into tokens for highlighting (tokenize of the browser version), as rana.tools.Highlight of the Scala
   implementation. Tokens are split as the lexer does, but errors do not stop it: an unclosed string runs to the end, and a
   word that starts like a number is one. Positions are code point offsets (from, to). *)
let upper c = c >= 65 && c <= 90
let digit c = c >= 48 && c <= 57

(* a word is cps from a to b *)
let word_kind cps a b =
  let w = Cp.slice cps a b in
  let c = cps.(a) in
  (* the part after the last `.` starts with a capital letter *)
  let type_name () =
    let k = ref b in
    while !k > a && cps.(!k - 1) <> 46 do decr k done;
    !k < b && upper cps.(!k)
  in
  if digit c || (c = 45 && b > a + 1 && digit cps.(a + 1)) then "number"
  else if Lexer.is_keyword w then "keyword"
  else
    match w with
    | "->" | "<-" | "|" | ".." | "..=" | "." -> "symbol"
    | "_" -> "wildcard"
    | _ -> if c = 95 then "private" else if type_name () then "type" else "identifier"

let tokenize (t : int array) =
  let n = Array.length t in
  let toks = ref [] in
  let push a b k = if b > a then toks := (a, b, k) :: !toks in
  let is i c = i < n && t.(i) = Char.code c in
  (* a word split as the lexer does: `..`, `..=`, the `.` of a lambda (`\x.`, `\x.body`) and `1..5` *)
  let rec words a b =
    if a < b then begin
      let len = b - a and c = t.(a) in
      let at i ch = i < b && t.(i) = Char.code ch in
      let dot = ref a in
      while !dot < b && t.(!dot) <> 46 do incr dot done;
      let dot = !dot in
      let numeric = digit c || (c = 45 && len > 1 && digit t.(a + 1)) in
      let split k = words a k; words k b in
      if at a '.' && at (a + 1) '.' then begin
        let k = if at (a + 2) '=' then a + 3 else a + 2 in
        push a k "symbol"; words k b
      end
      else if len = 1 && c = 46 then push a b "symbol"
      else if numeric && at (dot + 1) '.' then split dot
      else if t.(b - 1) = 46 && len > 1 && c <> 35 && not (digit c || c = 45) then begin
        words a (b - 1); push (b - 1) b "symbol"
      end
      else if c = 46 then begin push a (a + 1) "symbol"; words (a + 1) b end
      else if (not (digit c)) && c <> 45 && c <> 35 && dot < b && not (upper c || (c = 95 && len > 1 && upper t.(a + 1)))
      then split dot
      else push a b (word_kind t a b)
    end
  in
  (* code from i, with depth open brackets. Of an interpolation `\(`, it stops at the `)` that closes it *)
  let rec code i depth interp =
    if i >= n then n
    else
      let c = t.(i) in
      let symbol d = push i (i + 1) "symbol"; code (i + 1) (depth + d) interp in
      match Char.unsafe_chr (if c < 128 then c else 0) with
      | ',' | ':' | '\\' | '@' -> symbol 0
      | ')' when interp && depth = 0 -> i
      | '(' | '[' | '{' -> symbol 1
      | ')' | ']' | '}' -> symbol (-1)
      | ';' ->
        let e = ref i in
        while !e < n && t.(!e) <> 10 do incr e done;
        push i !e (if is (i + 1) ';' && is (i + 2) ';' then "doc-comment" else "comment");
        code !e depth interp
      | '"' -> code (string i (i + 1)) depth interp
      | _ when Lexer.is_space c || Lexer.unicode_space c -> code (i + 1) depth interp
      | _ ->
        let e = ref i in
        while !e < n && not (Lexer.is_delim t.(!e)) do incr e done;
        let e = max !e (i + 1) in
        let sugar =
          (c = 37 && e = i + 1 && is e '{')
          || (c = 35 && is e '(' && e <= i + 7 && List.mem (Cp.slice t i e) [ "#record"; "#copy"; "#re" ])
        in
        if sugar then begin push i (e + 1) "sugar"; code (e + 1) (depth + 1) interp end
        else begin words i e; code e depth interp end
  (* a string from j on, whose part since start is not pushed yet; gives the position after it *)
  and string start j =
    if j >= n then begin push start n "string"; n end
    else if is j '"' then begin push start (j + 1) "string"; j + 1 end
    else if is j '\\' && is (j + 1) '(' then begin
      push start j "string";
      push j (j + 2) "interpolation";
      let close = code (j + 2) 0 true in
      if close < n then begin push close (close + 1) "interpolation"; string (close + 1) (close + 1) end else n
    end
    else if is j '\\' then begin
      push start j "string";
      let e =
        if is (j + 1) 'u' && is (j + 2) '{' then begin
          let k = ref (j + 3) in
          while !k < n && t.(!k) <> 125 do incr k done;
          if !k < n then !k + 1 else min n (j + 2)
        end
        else min n (j + 2)
      in
      push j e "escape";
      string e e
    end
    else string start (j + 1)
  in
  let start = Lexer.start_offset t in
  (* a `#!` line, after a BOM *)
  if start > 1 then push (if t.(0) = 0xfeff then 1 else 0) start "comment";
  ignore (code start 0 false);
  List.rev !toks
