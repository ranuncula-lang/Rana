(* `rana fmt`: the source formatter (reference "Tools"). A port of rana.tools.Fmt of the Scala implementation.

   The tokens and line breaks of the source are kept (no line break is added or removed, except blank lines); only the
   spaces between tokens and the indentation change. Indentation goes 2 per level; inside `[ ]` and `%{ }` whose first
   element is on the line of the opening bracket, the following lines are aligned with it. Columns are counted per
   grapheme cluster; a cluster with an East_Asian_Width W or F character counts as 2. The caller checks the syntax
   first: a source with a syntax error is not formatted. *)

(* display width *)
let width s =
  if String.for_all (fun c -> c < '\x80') s then String.length s
  else
    Array.fold_left
      (fun n c ->
        let wide = Array.exists (Grapheme.in_ranges Unicode_data.east_asian_wide) (Cp.array c) in
        n + if wide then 2 else 1)
      0 (Grapheme.clusters s)

type kind = Word | Open | Close | Comma | Colon | Glue | Lam_dot | Str | Comment

(* a token, the line breaks before it, the spaces before it on its line *)
type token = { k : kind; s : string; nl : int; sp : int }

let scan (src : Source.t) start =
  let cps = src.cps in
  let n = Array.length cps in
  let at i = if i < n then cps.(i) else -1 in
  let toks = ref [] and nl = ref 0 and sp = ref 0 in
  let push k a z = toks := { k; s = Cp.slice cps a z; nl = !nl; sp = !sp } :: !toks; nl := 0; sp := 0 in
  (* lambda parameters: the depth of brackets where a `\` was seen, until its `.` *)
  let depth = ref 0 and lam = ref (-1) in
  let rec find ok i = if i < n && not (ok cps.(i)) then find ok (i + 1) else i in
  let rec go i =
    if i < n then
      let one k = push k i (i + 1); go (i + 1) in
      match cps.(i) with
      | 10 -> incr nl; sp := 0; go (i + 1)
      | 32 | 9 | 13 -> incr sp; go (i + 1)
      | 59 ->
        let stop = find (( = ) 10) i in
        let rec trim k = if k > i && Lexer.is_space cps.(k - 1) then trim (k - 1) else k in
        push Comment i (trim stop);
        go stop
      | 34 ->
        let stop = Lexer.string_end src i in
        push Str i stop;
        go stop
      | 40 | 91 | 123 -> incr depth; one Open
      | 41 | 93 | 125 -> decr depth; one Close
      | 44 -> one Comma
      | 58 -> one Colon
      | 92 -> lam := !depth; one Glue
      | 64 -> one Glue
      | _ -> word i (find Lexer.is_delim i)
  and word i stop =
    match Cp.slice cps i stop with
    | "!" -> push Glue i stop; go stop (* the mark of a strict field *)
    | ("%" | "#record" | "#copy" | "#re") as w when at stop = if w = "%" then 123 else 40 ->
      incr depth;
      push Open i (stop + 1);
      go (stop + 1)
    | _ ->
      let dot = if !lam = !depth then find (( = ) 46) i else stop in
      if dot < stop then begin
        (* the `.` that ends the parameters of a lambda; the rest of the word is the start of the body *)
        if dot > i then push Word i dot;
        push Lam_dot dot (dot + 1);
        lam := -1;
        go (dot + 1)
      end
      else (push Word i stop; go stop)
  in
  go start;
  Array.of_list (List.rev !toks)

type frame_kind = Block | Row | Bracket

(* an open bracket: the indent of its line, its kind, the column of its first element (`[ ]`, `%{ }`), and for blocks
   the indent of items and whether the next token starts one *)
type frame = { ind : int; kind : frame_kind; align : int option; items : int; mutable at_item : bool }

let format text =
  let src = Source.make "fmt" text in
  let start = Lexer.start_offset src.cps in
  let toks = scan src start in
  let n = Array.length toks in
  let b = Buffer.create (String.length text + 64) in
  Buffer.add_string b (Cp.slice src.cps 0 start);
  let col = ref 0 and line_ind = ref 0 in
  let put s =
    Buffer.add_string b s;
    match String.rindex_opt s '\n' with
    | None -> col := !col + width s
    | Some k -> col := width (String.sub s (k + 1) (String.length s - k - 1))
  in
  let bottom = { ind = 0; kind = Block; align = None; items = 0; at_item = true } in
  let stack = ref [] in
  let top () = match !stack with f :: _ -> f | [] -> bottom in
  let indent_of t =
    let f = top () in
    match f.kind with
    | _ when t.k = Close -> f.ind
    | Block -> if f.at_item then f.items else f.items + 2
    | Row -> f.ind + 2
    | Bracket -> Option.value f.align ~default:(f.ind + 2)
  in
  let space p t =
    let in_block = (top ()).kind = Block in
    match (p.k, t.k) with
    | _, Comment -> String.make (max 1 t.sp) ' '
    | Open, Close -> ""
    | Open, _ -> if p.s = "{" && in_block then " " else ""
    | Glue, _ -> ""
    | _, Close -> if t.s = "}" && in_block then " " else ""
    | _, (Comma | Colon | Lam_dot) -> ""
    | Word, _ when (p.s = ".." || p.s = "~") && t.sp = 0 -> ""
    | _ -> " "
  in
  (* the indent of a comment on its own line is that of the next line of code *)
  let rec code j = if j < n && toks.(j).k = Comment then code (j + 1) else j in
  Array.iteri
    (fun i t ->
      if i = 0 || t.nl > 0 then begin
        let j = code i in
        let ind = indent_of (if j < n then toks.(j) else t) in
        if i > 0 || start > 1 then Buffer.add_string b (String.make (max 1 (min t.nl 2)) '\n');
        Buffer.add_string b (String.make ind ' ');
        col := ind;
        line_ind := ind
      end
      else put (space toks.(i - 1) t);
      put t.s;
      (match t.k with
       | Comment | Close -> ()
       | k -> (top ()).at_item <- k = Comma);
      match t.k with
      | Open ->
        let row =
          t.s = "{" && i > 0 && toks.(i - 1).k = Word
          && (toks.(i - 1).s = "Eff" || String.ends_with ~suffix:".Eff" toks.(i - 1).s)
        in
        let aligned = i + 1 < n && toks.(i + 1).nl = 0 && toks.(i + 1).k <> Comment && toks.(i + 1).k <> Close in
        stack :=
          { ind = !line_ind;
            kind = (if row then Row else if t.s = "{" then Block else Bracket);
            align = (if (t.s = "[" || t.s = "%{") && aligned then Some !col else None);
            items = !line_ind + 2;
            at_item = true }
          :: !stack
      | Close -> stack := ( match !stack with _ :: r -> r | [] -> [])
      | _ -> ())
    toks;
  if n > 0 then Buffer.add_char b '\n';
  Buffer.contents b
