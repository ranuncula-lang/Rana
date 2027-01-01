(* Regular expressions in the syntax and with the matching rules of Rust's regex crate (reference "Regular
   expressions"), in plain OCaml: a parser and a simulation of the automaton that takes time proportional to
   |pattern| * |text|. Classes are sets of code points; the text is UTF-8. *)

type set = (int * int) list (* sorted, disjoint, not adjacent *)

type look = Start | End | Line_start | Line_end | Word | Not_word | Word_start | Word_end | Word_start_half | Word_end_half

type t =
  | Empty
  | Set of set
  | Look of look * bool (* whether word characters are Unicode's *)
  | Rep of t * int * int option * bool (* greedy *)
  | Cap of int * t
  | Cat of t list
  | Alt of t list

exception Error of string

(* ---- sets ---- *)
let max_cp = 0x10ffff

let normal l =
  let rec go = function
    | (a, b) :: (c, d) :: r when c <= b + 1 -> go ((a, max b d) :: r)
    | x :: r -> x :: go r
    | [] -> []
  in
  go (List.sort compare l)

let compl s =
  let rec go from = function
    | [] -> if from <= max_cp then [ (from, max_cp) ] else []
    | (a, b) :: r -> if a > from then (from, a - 1) :: go (b + 1) r else go (b + 1) r
  in
  (* without the surrogates, which no text contains *)
  List.concat_map
    (fun (a, b) ->
      (if a < 0xd800 then [ (a, min b 0xd7ff) ] else []) @ if b > 0xdfff then [ (max a 0xe000, b) ] else [])
    (go 0 s)

let union a b = normal (a @ b)
let inter a b = compl (union (compl a) (compl b))
let diff a b = inter a (compl b)

(* a table: a string of LEB128 numbers, in turn the distance to the next range and its length - 1 *)
let unpack s =
  let pos = ref 0 in
  let rec num sh =
    let c = Char.code s.[!pos] in
    incr pos;
    let v = (c land 127) lsl sh in
    if c > 127 then v lor num (sh + 7) else v
  in
  let rec go at acc =
    if !pos >= String.length s then List.rev acc
    else begin
      let a = at + num 0 in
      let b = a + num 0 in
      go (b + 1) ((a, b) :: acc)
    end
  in
  go 0 []

let perl_w = lazy (unpack Rx_tables.word)
let perl_d = lazy (unpack Rx_tables.digit)
let perl_s = lazy (unpack Rx_tables.space)
let ascii_w = [ (48, 57); (65, 90); (95, 95); (97, 122) ]
let ascii_s = [ (9, 13); (32, 32) ]

(* simple case folding: each character to the others that are equal without regard to case *)
let folds =
  lazy
    (let h = Hashtbl.create 3000 in
     List.iter
       (fun cls -> List.iter (fun c -> Hashtbl.replace h c (List.filter (fun d -> d <> c) cls)) cls)
       (let pos = ref 0 and prev = ref 0 and s = Rx_tables.folds in
        let rec num sh =
          let c = Char.code s.[!pos] in
          incr pos;
          let v = (c land 127) lsl sh in
          if c > 127 then v lor num (sh + 7) else v
        in
        let rec go acc =
          if !pos >= String.length s then acc
          else begin
            let n = num 0 in
            prev := !prev + num 0;
            let first = !prev in
            let at = ref first in
            go ((first :: List.init (n - 1) (fun _ -> at := !at + num 0; !at)) :: acc)
          end
        in
        go []);
     (h, normal (Hashtbl.fold (fun c _ l -> (c, c) :: l) h [])))

let fold_case unicode s =
  if unicode then begin
    let h, cased = Lazy.force folds in
    let extra = ref [] in
    List.iter
      (fun (a, b) -> for c = a to b do List.iter (fun d -> extra := (d, d) :: !extra) (Option.value (Hashtbl.find_opt h c) ~default:[]) done)
      (inter s cased);
    union s !extra
  end
  else
    union s
      (List.map (fun (a, b) -> (a + 32, b + 32)) (inter s [ (65, 90) ])
      @ List.map (fun (a, b) -> (a - 32, b - 32)) (inter s [ (97, 122) ]))

(* ---- the parser ---- *)
type flags = { i : bool; m : bool; s : bool; swap : bool; u : bool; x : bool; crlf : bool }

let posix_classes =
  [ ("alnum", [ (48, 57); (65, 90); (97, 122) ]); ("alpha", [ (65, 90); (97, 122) ]); ("ascii", [ (0, 127) ]);
    ("blank", [ (9, 9); (32, 32) ]); ("cntrl", [ (0, 31); (127, 127) ]); ("digit", [ (48, 57) ]);
    ("graph", [ (33, 126) ]); ("lower", [ (97, 122) ]); ("print", [ (32, 126) ]);
    ("punct", [ (33, 47); (58, 64); (91, 96); (123, 126) ]); ("space", ascii_s); ("upper", [ (65, 90) ]);
    ("word", ascii_w); ("xdigit", [ (48, 57); (65, 70); (97, 102) ]) ]

let property =
  let tbl = lazy (let h = Hashtbl.create 600 in List.iter (fun (k, v) -> Hashtbl.replace h k v) Rx_tables.properties; h) in
  fun name -> Option.map unpack (Hashtbl.find_opt (Lazy.force tbl) name)

let parse (pat : string) =
  let cp = Array.of_list (let d = ref [] and i = ref 0 in
    while !i < String.length pat do let u = String.get_utf_8_uchar pat !i in d := Uchar.to_int (Uchar.utf_decode_uchar u) :: !d; i := !i + Uchar.utf_decode_length u done;
    List.rev !d) in
  let n = Array.length cp in
  let fail ?first a b msg =
    (* the form of the crate for patterns of one line; first: another place to mark *)
    let mark a b = String.make (max 1 (b - a)) '^' in
    let caret =
      match first with
      | Some (c, d) -> String.make (4 + c) ' ' ^ mark c d ^ String.make (a - d) ' ' ^ mark a b
      | None -> String.make (4 + a) ' ' ^ mark a b
    in
    raise (Error (Printf.sprintf "regex parse error:\n    %s\n%s\nerror: %s" pat caret msg))
  in
  let pos = ref 0 and groups = ref 0 and names = ref [] and spans = ref [] in
  let at k = if !pos + k < n then cp.(!pos + k) else -1 in
  let is c = at 0 = Char.code c in
  let is_at k c = at k = Char.code c in
  let space c = (c >= 9 && c <= 13) || c = 32 || c = 0x85 || c = 0x200e || c = 0x200f || c = 0x2028 || c = 0x2029 in
  let rec skip fl =
    if fl.x then
      if space (at 0) then begin incr pos; skip fl end
      else if is '#' then begin while !pos < n && not (is '\n') do incr pos done; skip fl end
  in
  let word fl = if fl.u then Lazy.force perl_w else ascii_w in
  let hex_digit c = if c >= 48 && c <= 57 then c - 48 else if c >= 97 && c <= 102 then c - 87 else if c >= 65 && c <= 70 then c - 55 else -1 in
  let hex start k =
    (* after x, u or U *)
    let v =
      if is '{' then begin
        incr pos;
        let b = !pos in
        let v = ref 0 in
        while !pos < n && not (is '}') do
          let d = hex_digit (at 0) in
          if d < 0 then fail !pos (!pos + 1) "invalid hexadecimal digit";
          v := min (max_cp + 1) ((!v * 16) + d);
          incr pos
        done;
        if !pos >= n then fail start n "incomplete escape sequence, reached end of pattern prematurely";
        if !pos = b then fail (b - 1) (!pos + 1) "hexadecimal literal empty";
        incr pos;
        !v
      end
      else begin
        let v = ref 0 in
        for _ = 1 to k do
          if !pos >= n then fail start n "incomplete escape sequence, reached end of pattern prematurely";
          let d = hex_digit (at 0) in
          if d < 0 then fail !pos (!pos + 1) "invalid hexadecimal digit";
          v := (!v * 16) + d;
          incr pos
        done;
        !v
      end
    in
    if v > max_cp || (v >= 0xd800 && v <= 0xdfff) then fail start !pos "hexadecimal literal is not a Unicode scalar value";
    v
  in
  (* the escape at pos: a set or an assertion *)
  let escape fl =
    let start = !pos in
    incr pos;
    if !pos >= n then fail start n "incomplete escape sequence, reached end of pattern prematurely";
    let c = at 0 in
    incr pos;
    let one c = `Char c in
    let neg s = `Set (compl s) in
    match if c < 128 then Char.chr c else '\255' with
    | 'd' -> `Set (if fl.u then Lazy.force perl_d else [ (48, 57) ])
    | 'D' -> neg (if fl.u then Lazy.force perl_d else [ (48, 57) ])
    | 's' -> `Set (if fl.u then Lazy.force perl_s else ascii_s)
    | 'S' -> neg (if fl.u then Lazy.force perl_s else ascii_s)
    | 'w' -> `Set (word fl)
    | 'W' -> neg (word fl)
    | ('p' | 'P') as k ->
      let neg0 = k = 'P' in
      let name, neg0 =
        if is '{' then begin
          let b = !pos + 1 in
          while !pos < n && not (is '}') do incr pos done;
          if !pos >= n then fail start n "incomplete escape sequence, reached end of pattern prematurely";
          let s = Array.to_list (Array.sub cp b (!pos - b)) in
          incr pos;
          match s with 94 :: r -> (r, not neg0) | r -> (r, neg0)
        end
        else begin
          if !pos >= n then fail start n "incomplete escape sequence, reached end of pattern prematurely";
          incr pos;
          ([ cp.(!pos - 1) ], neg0)
        end
      in
      let name = String.concat "" (List.filter_map (fun c -> if c > 127 || c = 32 || c = 45 || c = 95 then None else Some (String.make 1 (Char.lowercase_ascii (Char.chr c)))) name) in
      let name, neg0 = match String.index_opt name '!' with
        | Some i when i + 1 < String.length name && name.[i + 1] = '=' -> (String.sub name 0 i ^ String.sub name (i + 1) (String.length name - i - 1), not neg0)
        | _ -> (String.map (fun c -> if c = ':' then '=' else c) name, neg0) in
      (match property name with
       | Some s -> if neg0 then neg s else `Set s
       | None -> fail start !pos "Unicode property not found")
    | 'x' -> one (hex start 2)
    | 'u' -> one (hex start 4)
    | 'U' -> one (hex start 8)
    | 'a' -> one 7 | 'f' -> one 12 | 't' -> one 9 | 'n' -> one 10 | 'r' -> one 13 | 'v' -> one 11
    | 'A' -> `Look Start
    | 'z' -> `Look End
    | 'b' ->
      let special = [ ("{start}", Word_start); ("{end}", Word_end); ("{start-half}", Word_start_half); ("{end-half}", Word_end_half) ] in
      let here (s, _) = String.length s <= n - !pos && List.for_all Fun.id (List.init (String.length s) (fun k -> is_at k s.[k])) in
      (match List.find_opt here special with
       | Some (s, l) -> pos := !pos + String.length s; `Look l
       | None -> `Look Word)
    | 'B' -> `Look Not_word
    | '<' -> `Look Word_start
    | '>' -> `Look Word_end
    | '0' .. '9' -> fail start !pos "backreferences are not supported"
    | 'a' .. 'z' | 'A' .. 'Z' | '\255' -> fail start !pos "unrecognized escape sequence"
    | _ when c < 33 || c = 127 -> fail start !pos "unrecognized escape sequence"
    | _ -> one c
  in
  (* a class from its [ *)
  let rec cls fl depth =
    let start = !pos in
    let unclosed () = fail start (start + 1) "unclosed character class" in
    if depth > 250 then fail start (start + 1) "exceeds the nest limit of 250";
    incr pos;
    skip fl;
    let neg = is '^' in
    if neg then begin incr pos; skip fl end;
    let fix s = if fl.i then fold_case fl.u s else s in
    let acc = ref [] in
    let add s = acc := List.rev_append s !acc in
    while is '-' do add [ (45, 45) ]; incr pos; skip fl done;
    if !acc = [] && is ']' then begin add [ (93, 93) ]; incr pos; skip fl end;
    let left = ref None in
    let finish () =
      let s = fix (normal !acc) in
      acc := [];
      left := Some (match !left with
        | None -> s
        | Some (l, '&') -> inter l s
        | Some (l, '-') -> diff l s
        | Some (l, _) -> diff (union l s) (inter l s)) |> Option.map (fun s -> (s, ' ')) in
    (* one end of a range or a set *)
    let item () =
      let a = !pos in
      if !pos >= n then unclosed ();
      if is '\\' then
        match escape fl with
        | `Look _ -> if at (-1) = Char.code 'b' then `Char 8 else fail a !pos "invalid escape sequence found in character class"
        | (`Char _ | `Set _) as x -> x
      else begin incr pos; `Char cp.(a) end
    in
    let rec loop () =
      skip fl;
      if !pos >= n then unclosed ()
      else if is ']' then begin incr pos; finish () end
      else if is '[' then begin
        let posix =
          if not (is_at 1 ':') then None
          else begin
            let k = ref 2 in
            let neg = is_at 2 '^' in
            if neg then incr k;
            let b = !k in
            while at !k >= 97 && at !k <= 122 do incr k done;
            if is_at !k ':' && is_at (!k + 1) ']' then
              let name = String.init (!k - b) (fun i -> Char.chr (at (b + i))) in
              Option.map (fun s -> pos := !pos + !k + 2; if neg then compl s else s) (List.assoc_opt name posix_classes)
            else None
          end
        in
        (match posix with Some s -> add s | None -> add (cls fl (depth + 1)));
        loop ()
      end
      else if (is '&' && is_at 1 '&') || (is '-' && is_at 1 '-') || (is '~' && is_at 1 '~') then begin
        let op = Char.chr (at 0) in
        pos := !pos + 2;
        finish ();
        left := Option.map (fun (l, _) -> (l, op)) !left;
        loop ()
      end
      else begin
        let a = !pos in
        let x = item () in
        skip fl;
        if is '-' && not (is_at 1 ']') && not (is_at 1 '-') && !pos + 1 < n then begin
          incr pos;
          skip fl;
          let b = !pos in
          let y = item () in
          match (x, y) with
          | `Char c, `Char d -> if c > d then fail a !pos "invalid character class range, the start must be <= the end"; add [ (c, d) ]
          | `Set _, _ -> fail a (b - 1) "invalid range boundary, must be a literal"
          | _ -> fail b !pos "invalid range boundary, must be a literal"
        end
        else (match x with `Char c -> add [ (c, c) ] | `Set s -> add s);
        loop ()
      end
    in
    loop ();
    let s = match !left with Some (s, _) -> s | None -> [] in
    if neg then compl s else s
  in
  let char fl c = Set (if fl.i then fold_case fl.u [ (c, c) ] else [ (c, c) ]) in
  let number () =
    while space (at 0) do incr pos done;
    let b = !pos in
    let v = ref 0 in
    while at 0 >= 48 && at 0 <= 57 do v := min 10_000_000 ((!v * 10) + at 0 - 48); incr pos done;
    let e = !pos in
    while space (at 0) do incr pos done;
    if e = b then None else Some !v
  in
  (* alternatives up to ) or the end; flags set inside last until there *)
  let rec alt fl depth =
    let fl = ref fl in
    let alts = ref [] and seq = ref [] in
    let close () = (match !seq with [] -> Empty | [ x ] -> x | l -> Cat (List.rev l)) in
    let rec loop () =
      skip !fl;
      if !pos >= n || is ')' then ()
      else begin
        let start = !pos in
        (match if at 0 < 128 then Char.chr (at 0) else 'x' with
        | '|' -> incr pos; alts := close () :: !alts; seq := []
        | ('*' | '+' | '?' | '{') as c ->
          let missing () = fail start (start + 1) "repetition operator missing expression" in
          let lo, hi =
            match c with
            | '*' -> incr pos; (0, None)
            | '+' -> incr pos; (1, None)
            | '?' -> incr pos; (0, Some 1)
            | _ ->
              if !seq = [] then missing ();
              incr pos;
              let unclosed () = fail start !pos "unclosed counted repetition" in
              if !pos >= n then unclosed ();
              let lo = number () in
              let r =
                if is ',' then begin
                  incr pos;
                  let hi = number () in
                  if lo = None && hi = None then fail !pos (!pos + 1) "repetition quantifier expects a valid decimal";
                  (Option.value lo ~default:0, hi)
                end
                else match lo with Some k -> (k, Some k) | None -> fail !pos (!pos + 1) "repetition quantifier expects a valid decimal"
              in
              if not (is '}') then unclosed ();
              incr pos;
              (match r with lo, Some hi when lo > hi -> fail start !pos "invalid repetition count range, the start must be <= the end" | _ -> ());
              r
          in
          let lazy_ = is '?' in
          if lazy_ then incr pos;
          (match !seq with
           | [] -> missing ()
           | x :: r -> seq := Rep (x, lo, hi, lazy_ = !fl.swap) :: r)
        | '(' -> (
          if depth > 250 then fail start (start + 1) "exceeds the nest limit of 250";
          let inside fl wrap =
            let r = alt fl (depth + 1) in
            if not (is ')') then fail start (start + 1) "unclosed group";
            incr pos;
            seq := wrap r :: !seq
          in
          incr pos;
          let named k =
            pos := !pos + k;
            let b = !pos in
            while !pos < n && not (is '>') do
              let c = at 0 in
              let letter = c = 95 || (c < 128 && List.exists (fun (x, y) -> x <= c && c <= y) [ (65, 90); (97, 122) ]) || (c > 127 && List.exists (fun (x, y) -> x <= c && c <= y) (Option.get (property "alphabetic"))) in
              if not (letter || (!pos > b && ((c >= 48 && c <= 57) || c = 46 || c = 91 || c = 93))) then
                fail !pos (!pos + 1) "invalid capture group character";
              incr pos
            done;
            if !pos >= n then fail n n "unclosed capture group name";
            if !pos = b then fail b b "empty capture group name";
            let name = let o = Buffer.create 8 in Array.iter (fun c -> Buffer.add_utf_8_uchar o (Uchar.of_int c)) (Array.sub cp b (!pos - b)); Buffer.contents o in
            (match List.assoc_opt name !spans with
             | Some first -> fail ~first b !pos "duplicate capture group name"
             | None -> spans := (name, (b, !pos)) :: !spans);
            incr pos;
            incr groups;
            let g = !groups in
            names := (name, g) :: !names;
            inside !fl (fun r -> Cap (g, r))
          in
          if not (is '?') then begin incr groups; let g = !groups in inside !fl (fun r -> Cap (g, r)) end
          else if is_at 1 'P' && is_at 2 '<' then named 3
          else if (is_at 1 '=' || is_at 1 '!') || (is_at 1 '<' && (is_at 2 '=' || is_at 2 '!')) then
            fail start (!pos + if is_at 1 '<' then 3 else 2) "look-around, including look-ahead and look-behind, is not supported"
          else if is_at 1 '<' then named 2
          else begin
            incr pos;
            let on = ref true and f = ref !fl and seen = ref 0 in
            let stop = ref false in
            while not !stop do
              if !pos >= n then fail start (start + 1) "unclosed group";
              let c = at 0 in
              let v = !on in
              incr pos;
              incr seen;
              match if c < 128 then Char.chr c else '\255' with
              | 'i' -> f := { !f with i = v }
              | 'm' -> f := { !f with m = v }
              | 's' -> f := { !f with s = v }
              | 'U' -> f := { !f with swap = v }
              | 'u' -> f := { !f with u = v }
              | 'x' -> f := { !f with x = v }
              | 'R' -> f := { !f with crlf = v }
              | '-' -> on := false
              | ':' -> stop := true; inside !f Fun.id
              | ')' ->
                if !seen = 1 then fail (start + 1) (start + 2) "repetition operator missing expression";
                stop := true;
                fl := !f
              | _ -> fail (!pos - 1) !pos "unrecognized flag"
            done
          end)
        | '[' -> seq := Set (cls !fl 0) :: !seq
        | '.' ->
          incr pos;
          seq := Set (compl (if !fl.s then [] else if !fl.crlf then [ (10, 10); (13, 13) ] else [ (10, 10) ])) :: !seq
        | '^' -> incr pos; seq := Look ((if !fl.m then Line_start else Start), true) :: !seq
        | '$' -> incr pos; seq := Look ((if !fl.m then Line_end else End), true) :: !seq
        | '\\' ->
          seq :=
            (match escape !fl with
             | `Char c -> char !fl c
             | `Set s -> Set (if !fl.i then fold_case !fl.u s else s)
             | `Look l -> Look (l, !fl.u))
            :: !seq
        | _ -> incr pos; seq := char !fl cp.(start) :: !seq);
        loop ()
      end
    in
    loop ();
    match !alts with [] -> close () | l -> Alt (List.rev (close () :: l))
  in
  let r = alt { i = false; m = false; s = false; swap = false; u = true; x = false; crlf = false } 0 in
  if !pos < n then fail !pos (!pos + 1) "unopened group";
  (r, !groups, List.rev !names)

(* ---- the automaton ---- *)
type instr =
  | Char of string * (int * int) array * int ref (* ASCII characters as 128 bytes; the other ranges; the next *)
  | Split of int ref * int ref (* the first is preferred *)
  | Save of int * int ref
  | Assert of look * bool * int ref
  | Jump of int ref
  | Match

type prog = { code : instr array; start : int; nslots : int; names : (string * int) list; seen : int array; mutable gen : int }

let rec min_len = function
  | Empty | Look _ -> 0
  | Set _ -> 1
  | Rep (_, 0, _, _) -> 0
  | Rep (x, n, _, _) -> if min_len x = 0 then 0 else n
  | Cap (_, x) -> min_len x
  | Cat l -> List.fold_left (fun a x -> a + min_len x) 0 l
  | Alt l -> List.fold_left (fun a x -> min a (min_len x)) max_int l

let limit = 400_000

(* the same automaton as the crate's, so that empty matches inside repetitions are tried in the same order *)
let compile_ast (ast, groups, names) =
  let code = ref (Array.make 64 Match) and len = ref 0 in
  let add i =
    if !len >= limit then raise (Error "Compiled regex exceeds size limit of 10485760 bytes.");
    if !len = Array.length !code then code := Array.append !code (Array.make !len Match);
    !code.(!len) <- i;
    incr len;
    !len - 1
  in
  let sets = Hashtbl.create 16 in
  let char s next =
    let ascii, wide =
      match Hashtbl.find_opt sets s with
      | Some x -> x
      | None ->
        let x =
          ( String.init 128 (fun c -> if List.exists (fun (a, b) -> a <= c && c <= b) s then '\001' else '\000'),
            Array.of_list (List.filter (fun (_, b) -> b > 127) s) )
        in
        Hashtbl.replace sets s x;
        x
    in
    Char (ascii, wide, next)
  in
  (* code for x followed by what the returned references are set to *)
  let rec go x =
    match x with
    | Empty -> let r = ref 0 in (add (Jump r), [ r ])
    | Set s -> let r = ref 0 in (add (char s r), [ r ])
    | Look (l, u) -> let r = ref 0 in (add (Assert (l, u, r)), [ r ])
    | Cap (g, x) ->
      let a = ref 0 and b = ref 0 in
      let s = add (Save (2 * g, a)) in
      let sx, ex = go x in
      a := sx;
      let e = add (Save ((2 * g) + 1, b)) in
      patch ex e;
      (s, [ b ])
    | Cat [] -> go Empty
    | Cat (x :: l) ->
      List.fold_left (fun (s, e) y -> let sy, ey = go y in patch e sy; (s, ey)) (go x) l
    | Alt l ->
      let rec alts = function
        | [] -> go Empty
        | [ x ] -> go x
        | x :: l ->
          let a = ref 0 and b = ref 0 in
          let s = add (Split (a, b)) in
          let sx, ex = go x in
          a := sx;
          let sl, el = alts l in
          b := sl;
          (s, ex @ el)
      in
      alts l
    | Rep (x, lo, None, greedy) ->
      if lo = 0 && min_len x > 0 then begin
        let sp, inner, out = split greedy in
        let sx, ex = go x in
        inner := sx;
        patch ex sp;
        (sp, [ out ])
      end
      else if lo = 0 then begin
        (* (x+)? *)
        let q, qi, qo = split greedy in
        let sx, ex = go x in
        qi := sx;
        let p, pi, po = split greedy in
        patch ex p;
        pi := sx;
        (q, [ qo; po ])
      end
      else begin
        let before = if lo > 1 then Some (exactly x (lo - 1)) else None in
        let sx, ex = go x in
        let p, pi, po = split greedy in
        patch ex p;
        pi := sx;
        match before with None -> (sx, [ po ]) | Some (s, e) -> patch e sx; (s, [ po ])
      end
    | Rep (x, lo, Some hi, greedy) ->
      let s, e = exactly x lo in
      let e = ref e and outs = ref [] in
      for _ = lo + 1 to hi do
        let sp, inner, out = split greedy in
        patch !e sp;
        outs := out :: !outs;
        let sx, ex = go x in
        inner := sx;
        e := ex
      done;
      (s, !e @ !outs)
  and split greedy =
    let a = ref 0 and b = ref 0 in
    let s = add (if greedy then Split (a, b) else Split (b, a)) in
    (s, a, b)
  and exactly x = function
    | 0 -> go Empty
    | n ->
      let first = go x in
      let r = ref first in
      for _ = 2 to n do
        let s, e = !r in
        let sx, ex = go x in
        patch e sx;
        r := (s, ex)
      done;
      !r
  and patch refs s = List.iter (fun r -> r := s) refs in
  let start, e = go (Cap (0, ast)) in
  patch e (add Match);
  let code = Array.sub !code 0 !len in
  { code; start; nslots = 2 * (groups + 1); names; seen = Array.make (Array.length code) 0; gen = 0 }

let compile pat = compile_ast (parse pat)

(* ---- matching ---- *)
let in_ranges r c =
  let lo = ref 0 and hi = ref (Array.length r) in
  while !lo < !hi do
    let m = (!lo + !hi) / 2 in
    if snd r.(m) < c then lo := m + 1 else hi := m
  done;
  !lo < Array.length r && fst r.(!lo) <= c

let word_table = lazy (Array.of_list (Lazy.force perl_w))

let is_word u c =
  if c < 128 then (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || c = 95
  else u && in_ranges (Lazy.force word_table) c

let look l u s i =
  let n = String.length s in
  let before () =
    i > 0
    && (let k = ref (i - 1) in
        while Char.code s.[!k] land 0xc0 = 0x80 do decr k done;
        is_word u (Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar s !k))))
  in
  let after () = i < n && is_word u (Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar s i))) in
  match l with
  | Start -> i = 0
  | End -> i = n
  | Line_start -> i = 0 || s.[i - 1] = '\n'
  | Line_end -> i = n || s.[i] = '\n'
  | Word -> before () <> after ()
  | Not_word -> before () = after ()
  | Word_start -> (not (before ())) && after ()
  | Word_end -> before () && not (after ())
  | Word_start_half -> not (before ())
  | Word_end_half -> not (after ())

type threads = { mutable n : int; pcs : int array; slots : int array array }

(* the slots of the leftmost match from `from` on, by the preference of the pattern; only the first `want` slots *)
let exec p s from ~anchored ~want =
  let m = Array.length p.code in
  let fresh () = { n = 0; pcs = Array.make m 0; slots = Array.make m [||] } in
  let cur = ref (fresh ()) and next = ref (fresh ()) in
  let none = Array.make want (-1) in
  let len = String.length s in
  let found = ref None in
  let rec add l pc slots i =
    if p.seen.(pc) <> p.gen then begin
      p.seen.(pc) <- p.gen;
      match p.code.(pc) with
      | Jump r -> add l !r slots i
      | Split (a, b) -> add l !a slots i; add l !b slots i
      | Save (k, r) ->
        if k < want then begin
          let c = Array.copy slots in
          c.(k) <- i;
          add l !r c i
        end
        else add l !r slots i
      | Assert (k, u, r) -> if look k u s i then add l !r slots i
      | Char _ | Match -> l.pcs.(l.n) <- pc; l.slots.(l.n) <- slots; l.n <- l.n + 1
    end
  in
  let i = ref from and go = ref true in
  p.gen <- p.gen + 1;
  while !go do
    if !found = None && ((not anchored) || !i = from) then add !cur p.start none !i;
    if !cur.n = 0 && (!found <> None || anchored) then go := false
    else begin
      let c, width =
        if !i >= len then (-1, 1)
        else
          let c = Char.code (String.unsafe_get s !i) in
          if c < 128 then (c, 1)
          else let d = String.get_utf_8_uchar s !i in (Uchar.to_int (Uchar.utf_decode_uchar d), Uchar.utf_decode_length d)
      in
      p.gen <- p.gen + 1;
      let l = !cur and nx = !next in
      nx.n <- 0;
      (try
         for k = 0 to l.n - 1 do
           match p.code.(l.pcs.(k)) with
           | Match -> found := Some l.slots.(k); raise_notrace Exit
           | Char (ascii, wide, r) ->
             if c >= 0 && if c < 128 then String.unsafe_get ascii c = '\001' else in_ranges wide c then
               add nx !r l.slots.(k) (!i + width)
           | _ -> ()
         done
       with Exit -> ());
      cur := nx;
      next := l;
      if !i >= len then go := false else i := !i + width
    end
  done;
  !found

(* ---- what the built-ins do ---- *)
type engine = { find : string -> int -> want:int -> int array option; whole : string -> bool; group_names : (string * int) list; slots : int }

let pike pat =
  let p = compile pat in
  let w = lazy (compile ("\\A(?:" ^ pat ^ ")\\z")) in
  { find = (fun s i ~want -> exec p s i ~anchored:false ~want); slots = p.nslots; group_names = p.names;
    whole = (fun s -> exec (Lazy.force w) s 0 ~anchored:true ~want:0 <> None) }

let make : (string -> engine) ref = ref pike

(* the matches in turn; an empty match right after the one before is passed over *)
let iter e s ~want f =
  let n = String.length s in
  let rec go i last =
    if i <= n then
      match e.find s i ~want with
      | None -> ()
      | Some m when m.(0) = m.(1) && m.(1) = last ->
        if i < n then go (i + Uchar.utf_decode_length (String.get_utf_8_uchar s i)) (-1) else ()
      | Some m -> f m; go m.(1) m.(1)
  in
  go 0 (-1)

let sub s m k = if m.(2 * k) < 0 || m.((2 * k) + 1) < 0 then None else Some (String.sub s m.(2 * k) (m.((2 * k) + 1) - m.(2 * k)))
let find e s = Option.map (fun m -> Option.get (sub s m 0)) (e.find s 0 ~want:2)
let find_all e s = let l = ref [] in iter e s ~want:2 (fun m -> l := Option.get (sub s m 0) :: !l); List.rev !l
let groups e s = Option.map (fun m -> List.init (e.slots / 2) (sub s m)) (e.find s 0 ~want:e.slots)

let named_groups e s =
  Option.map
    (fun m -> List.sort compare (List.filter_map (fun (n, g) -> Option.map (fun v -> (n, v)) (sub s m g)) e.group_names))
    (e.find s 0 ~want:e.slots)

let split e s =
  let l = ref [] and at = ref 0 in
  iter e s ~want:2 (fun m -> l := String.sub s !at (m.(0) - !at) :: !l; at := m.(1));
  List.rev (String.sub s !at (String.length s - !at) :: !l)

(* $1, $name, ${name} and $$ in the replacement *)
let expand e rep =
  let n = String.length rep in
  let word c = match c with '0' .. '9' | 'a' .. 'z' | 'A' .. 'Z' | '_' -> true | _ -> false in
  let group name =
    match if String.for_all (fun c -> c >= '0' && c <= '9') name then int_of_string_opt name else None with
    | Some g -> `Group g
    | None -> ( match List.assoc_opt name e.group_names with Some g -> `Group g | None -> `Text "")
  in
  let rec go i from acc =
    let text j acc = if j > from then `Text (String.sub rep from (j - from)) :: acc else acc in
    if i >= n then List.rev (text n acc)
    else if rep.[i] <> '$' then go (i + 1) from acc
    else if i + 1 < n && rep.[i + 1] = '$' then go (i + 2) (i + 2) (`Text "$" :: text i acc)
    else if i + 1 < n && rep.[i + 1] = '{' then
      match String.index_from_opt rep i '}' with
      | Some j -> go (j + 1) (j + 1) (group (String.sub rep (i + 2) (j - i - 2)) :: text i acc)
      | None -> go (i + 1) from acc
    else begin
      let j = ref (i + 1) in
      while !j < n && word rep.[!j] do incr j done;
      if !j = i + 1 then go (i + 1) from acc else go !j !j (group (String.sub rep (i + 1) (!j - i - 1)) :: text i acc)
    end
  in
  go 0 0 []

let replace e rep s =
  let parts = expand e rep in
  let want = if List.exists (function `Group g -> g > 0 | _ -> false) parts then e.slots else 2 in
  let b = Buffer.create (String.length s) and at = ref 0 in
  iter e s ~want (fun m ->
      Buffer.add_substring b s !at (m.(0) - !at);
      at := m.(1);
      List.iter
        (function
          | `Text t -> Buffer.add_string b t
          | `Group g -> if g < e.slots / 2 then Option.iter (Buffer.add_string b) (sub s m g))
        parts);
  Buffer.add_substring b s !at (String.length s - !at);
  Buffer.contents b
