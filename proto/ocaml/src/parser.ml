(* The parser. Every item of a block ends with a Comma token. The right side of a binding is classified as a type
   annotation or a value; for that the parser needs the names of the types defined anywhere in the program. *)
open Source
open Lexer
open Syntax

module Type_names = struct
  type t = (string, unit) Hashtbl.t

  let create () : t =
    let h = Hashtbl.create 64 in
    List.iter (fun n -> Hashtbl.replace h n ()) builtin_types;
    h

  let rec collect (h : t) toks =
    let n = Array.length toks in
    Array.iteri
      (fun i t ->
        match t.tok with
        | Kw ("type" | "alias" | "effect") when i + 1 < n -> (
          match toks.(i + 1).tok with Name s -> Hashtbl.replace h s () | _ -> ())
        | Interp parts -> List.iter (function PCode (ts, _) -> collect h ts | _ -> ()) parts
        | _ -> ())
      toks

  let is_type_head h n = is_upper_name n && Hashtbl.mem h (last_segment n)
end

let is_open = function Sym ("(" | "[" | "{" | "%{" | "#record(" | "#copy(" | "#re(") -> true | _ -> false
let is_close = function Sym (")" | "]" | "}") -> true | _ -> false
let err p code msg = Diag.syntax p code msg
let sf = Printf.sprintf

(* `!` marks a strict field and can only be written in the constructors of `type` *)
let check_bangs toks =
  let depth = ref 0 and in_type = ref (-1) in
  Array.iter
    (fun t ->
      match t.tok with
      | Kw "type" when !in_type < 0 -> in_type := !depth
      | x when is_open x -> incr depth
      | x when is_close x ->
        decr depth;
        if !in_type >= 0 && !depth < !in_type then in_type := -1
      | Comma -> if !in_type = !depth then in_type := -1
      | Sym "!" when !in_type < 0 ->
        err t.pos "E0390"
          "`!` marks a strict field and can only be written before the type of a field of a constructor in `type` (`type Point: | Point !Num !Num,`)"
      | _ -> ())
    toks

type p = { toks : token array; types : Type_names.t; internal : bool; mutable i : int }

let peek p = p.toks.(p.i)
let tk p = p.toks.(p.i).tok
let peek_at p k = let n = Array.length p.toks in if p.i + k < n then p.toks.(p.i + k) else p.toks.(n - 1)
let tk_at p k = (peek_at p k).tok
let advance p = if p.i < Array.length p.toks - 1 then p.i <- p.i + 1
let next p = let t = peek p in advance p; t
let pos p = (peek p).pos

let expected p what =
  let t = peek p in
  match t.tok with
  | Kw "if" when what = "an expression" ->
    err t.pos "E0126"
      "`if` only starts the guard of a `case` arm (`| p if condition -> e`); to choose between two values, write `case condition | True -> a | False -> b`"
  | _ -> err t.pos "E0262" (sf "expected %s, but found `%s`" what (tok_text t.tok))

let expect_sym p c what = match tk p with Sym x when x = c -> next p | _ -> expected p what
let expect_sym_ p c what = ignore (expect_sym p c what)
let prev_stop p = if p.i = 0 then pos p else { (pos p) with off = p.toks.(p.i - 1).stop }
let comma_msg = "expected `,` here (every item of a block, including the last one, ends with `,`)"

let expect_comma p =
  let t = peek p in
  match t.tok with
  | Comma -> advance p
  | Sym "}" | Eof -> err (prev_stop p) "E0119" comma_msg
  | _ when t.line_start -> err (prev_stop p) "E0119" comma_msg
  | _ ->
    err t.pos "E0123"
      (sf "expected `,` or the rest of the item, but found `%s` (every item of a block ends with `,`)" (tok_text t.tok))

(* when an error occurs in an item and a line inside it starts like a new item, report the missing `,` instead *)
let comma_hint p start (epos : pos) =
  let toks = p.toks in
  let n = Array.length toks in
  let starts_item j =
    j + 1 < n
    &&
    match (toks.(j).tok, toks.(j + 1).tok) with
    | Name _, Sym (":" | "<-" | "@") -> true
    | Kw ("type" | "alias" | "effect" | "project"), _ -> true
    | _ -> false
  in
  let rec go j depth =
    if j < n && toks.(j).pos.off <= epos.off && toks.(j).tok <> Eof then begin
      let t = toks.(j).tok in
      if is_open t then go (j + 1) (depth + 1)
      else if is_close t then go (j + 1) (depth - 1)
      else if depth = 0 && toks.(j).line_start && starts_item j && toks.(j).pos.src == epos.src then
        Some { epos with off = toks.(j - 1).stop }
      else go (j + 1) depth
    end
    else None
  in
  go (start + 1) 0

let with_comma_hint p f =
  let start = p.i in
  try f ()
  with Diag.Error { kind = Syntax; code; pos = Some ep; _ } as e when code <> "E0119" -> (
    match comma_hint p start ep with Some q -> err q "E0119" comma_msg | None -> raise e)

let no_extra_comma p =
  if tk p = Comma then err (pos p) "E0124" "this `,` ends no item (write `,` once after each item)"

(* index of the token closing the bracket opened at index k *)
let matching p k =
  let n = Array.length p.toks in
  let rec go j depth =
    if j >= n then None
    else
      let t = p.toks.(j).tok in
      if is_open t then go (j + 1) (depth + 1)
      else if is_close t then if depth = 1 then Some j else go (j + 1) (depth - 1)
      else if t = Eof then None
      else go (j + 1) depth
  in
  go k 0

(* end (exclusive) of the right side starting at index k *)
let rhs_end p k =
  let n = Array.length p.toks in
  let rec go j depth =
    if j >= n then j
    else
      let t = p.toks.(j).tok in
      if is_open t then go (j + 1) (depth + 1)
      else if is_close t then if depth = 0 then j else go (j + 1) (depth - 1)
      else if depth = 0 && match t with Comma | Eof | Kw "deprecated" -> true | _ -> false then j
      else go (j + 1) depth
  in
  go k 0

(* ---------------- types ---------------- *)

let tatom_start p = match tk p with Name n -> n <> "|>" | Sym ("(" | "{") -> true | _ -> false

let rec many cond one = if cond () then let x = one () in x :: many cond one else []

let rec parse_type p : ty =
  let l = parse_tapp p in
  match tk p with
  | Sym "->" ->
    let q = (next p).pos in
    let r = parse_type p in
    TArrow (l, r, q)
  | _ -> l

and parse_tapp p =
  let head = parse_tatom p in
  match many (fun () -> tatom_start p) (fun () -> parse_tatom p) with
  | [] -> head
  | args -> TApp (head, args, ty_pos head)

and parse_tatom p : ty =
  let t = peek p in
  match t.tok with
  | Name n when is_upper_name n -> advance p; TName (n, t.pos)
  | Name n when is_lower_start n -> advance p; TVar (n, t.pos)
  | Sym "(" when tk_at p 1 = Kw "has" ->
    advance p;
    advance p;
    let names =
      many
        (fun () -> match tk p with Name n -> n <> "|>" | _ -> false)
        (fun () -> let t = next p in ((match t.tok with Name n -> n | _ -> ""), t.pos))
    in
    if names = [] then err (pos p) "E0389" "write the names after `has`, such as `(has inspect)`";
    expect_sym_ p ")" "`)` after the names of `(has ...)`";
    THas (names, t.pos)
  | Sym "(" ->
    advance p;
    let ty = parse_type p in
    expect_sym_ p ")" "`)`";
    ty
  | Sym "{" ->
    advance p;
    let rec go effs tail =
      match tk p with
      | Sym "}" -> advance p; TRow (List.rev effs, tail, t.pos)
      | Comma ->
        err (pos p) "E0386"
          "`,` cannot be used in an effect row (separate the effects with spaces, and wrap applied effects in parentheses: `{Io (Fail Error)}`)"
      | Sym ".." -> (
        let dt = next p in
        if tail <> None then err dt.pos "E0370" "an effect row can have only one `..`";
        match tk p with
        | Name v when is_lower_start v ->
          let q = pos p in
          advance p;
          go effs (Some (v, q))
        | _ -> err dt.pos "E0371" "write a type variable after `..` in an effect row")
      | _ ->
        if tail <> None then err (pos p) "E0372" "`..r` must be the last part of an effect row";
        let e = parse_tatom p in
        go (e :: effs) tail
    in
    go [] None
  | NumT _ | FloatT _ | Str _ | Interp _ ->
    err t.pos "E0263"
      "a literal cannot appear in a type (if this is a value, wrap the whole right side in parentheses, like `p: (Point 0 0)`)"
  | _ -> expected p "a type"

(* ---------------- patterns ---------------- *)

let pat_start p = match tk p with Name n -> n <> "|>" | NumT _ | FloatT _ | Str _ | Sym ("(" | "[") -> true | _ -> false

let rec parse_pat p : pat =
  let t = peek p in
  match t.tok with
  | Name n when is_upper_name n ->
    advance p;
    PCon (n, t.pos, many (fun () -> pat_start p) (fun () -> parse_parg p))
  | _ -> parse_patom p

and parse_parg p =
  match (tk p, tk_at p 1) with
  | Sym "(", Name f when is_lower_start f && f <> "_" ->
    let q = (peek_at p 1).pos in
    advance p;
    advance p;
    let sub = if tk p = Sym ")" then None else Some (parse_pat p) in
    expect_sym_ p ")" "`)`";
    AField (f, q, sub)
  | _ -> APat (parse_patom p)

and parse_patom p : pat =
  let t = peek p in
  match t.tok with
  | Name "_" -> advance p; PWild t.pos
  | Name n when is_upper_name n -> advance p; PCon (n, t.pos, [])
  | Name n when is_lower_start n ->
    advance p;
    if String.contains n '.' then err t.pos "E0264" (sf "`%s` in a pattern must not contain `.`" n);
    PVar (n, t.pos)
  | NumT q -> advance p; PNum (NNum q, t.pos)
  | FloatT f -> advance p; PNum (NFloat f, t.pos)
  | Str x -> advance p; PStr (x, t.pos)
  | Interp _ -> err t.pos "E0265" "a string with `\\( )` cannot be a pattern"
  | Sym "(" ->
    advance p;
    let q = parse_pat p in
    expect_sym_ p ")" "`)`";
    q
  | Sym "[" ->
    advance p;
    let rec go front rest back =
      match tk p with
      | Sym "]" -> advance p; PList (List.rev front, rest, List.rev back, t.pos)
      | Sym ".." -> (
        let dp = (next p).pos in
        if rest <> None then err dp "E0266" "a list pattern can contain `..` only once";
        match tk p with
        | Name n when is_lower_start n ->
          let q = pos p in
          advance p;
          go front (Some (n, q)) back
        | _ -> err dp "E0267" "write a name or `_` after `..`")
      | _ ->
        let q = parse_patom p in
        if rest = None then go (q :: front) rest back else go front rest (q :: back)
    in
    go [] None []
  | Name n -> err t.pos "E0268" (sf "`%s` cannot be used in a pattern" n)
  | _ -> expected p "a pattern"

(* ---------------- expressions ---------------- *)

let prefix_start p = match tk p with Sym "\\" | Kw ("case" | "do" | "extern" | "handle") -> true | _ -> false

let atom_start p =
  match tk p with
  | Name n -> n <> "|>"
  | NumT _ | FloatT _ | Str _ | Interp _ -> true
  | Sym ("(" | "[" | "{" | "%{" | "#record(" | "#copy(" | "#re(") -> true
  | _ -> false

let destr_ahead p =
  match matching p p.i with
  | Some j -> j + 1 < Array.length p.toks && p.toks.(j + 1).tok = Sym ":"
  | None -> false

(* k: index of the first token of the right side *)
let classify_is_ann p k =
  let toks = p.toks in
  let n = Array.length toks in
  let e = rhs_end p k in
  if e = k then err toks.(k).pos "E0281" "the right side of the binding is empty";
  let has_next = k + 1 < n && toks.(k + 1).tok = Kw "has" in
  match toks.(k).tok with
  | Sym "\\" | Kw ("case" | "do" | "extern" | "handle") | Sym "{" -> false
  | Sym "(" when matching p k = Some (e - 1) && not has_next -> false
  | Sym "(" when has_next -> true
  | _ ->
    let rec go j depth =
      if j >= e then match toks.(k).tok with Name n -> Type_names.is_type_head p.types n | _ -> false
      else
        let t = toks.(j).tok in
        if is_open t then go (j + 1) (depth + 1)
        else if is_close t then go (j + 1) (depth - 1)
        else if depth = 0 && match t with Sym "->" | Kw "where" -> true | _ -> false then true
        else go (j + 1) depth
    in
    go k 0

let deprecation p : deprec =
  match tk p with
  | Kw "deprecated" ->
    let t = next p in
    let r =
      match (next p).tok with
      | Str d -> Some (d, t.pos)
      | _ -> err t.pos "E0280" "write `deprecated \"description\"`"
    in
    if tk p = Kw "deprecated" then err (pos p) "E0293" "`deprecated` is written twice";
    r
  | _ -> None

let binding_name p (t : token) n =
  if is_upper_name n && not (String.contains n '.' && p.internal) then
    err t.pos "E0282"
      (sf "`%s`: a binding name must not start with an uppercase letter (types are defined with `type`)" n);
  if String.contains n '.' && not p.internal then
    err t.pos "E0283"
      (sf "the binding name `%s` must not contain `.` (a full name can be written only on the left of an implementation, `%s @Type: ...`)" n n)

let parse_where p : where list =
  let out = ref [] in
  while tk p = Kw "where" do
    advance p;
    let before = List.length !out in
    let rec go () =
      match (tk p, tk_at p 1) with
      | Name v, Kw "has" when is_lower_start v ->
        let vt = next p in
        advance p;
        let names =
          many
            (fun () -> match (tk p, tk_at p 1) with Name _, Kw "has" -> false | Name _, _ -> true | _ -> false)
            (fun () -> let t = next p in ((match t.tok with Name n -> n | _ -> ""), t.pos))
        in
        if names = [] then err vt.pos "E0284" "write the names after `has`";
        out := { wv = v; wvpos = vt.pos; names } :: !out;
        go ()
      | _ -> ()
    in
    go ();
    if List.length !out = before then expected p "`type-variable has name...` after `where`"
  done;
  List.rev !out

let type_params p =
  many
    (fun () -> match tk p with Name v -> is_lower_start v | _ -> false)
    (fun () -> let t = next p in ((match t.tok with Name s -> s | _ -> ""), t.pos))

(* items of a { } until the closing `}` (consumed); each ends with `,` *)
let parse_lines p one =
  let rec go acc =
    no_extra_comma p;
    match tk p with
    | Sym "}" -> advance p; List.rev acc
    | Eof -> expected p "`}`"
    | _ ->
      let x = with_comma_hint p (fun () -> let x = one () in expect_comma p; x) in
      go (x :: acc)
  in
  go []

let ctor_name p what =
  match tk p with
  | Name n when is_upper_name n -> let q = (next p).pos in (n, q)
  | _ -> err (pos p) "E0276" (sf "`%s` must start with a constructor name" what)

let parse_type_def p : tdef =
  advance p;
  let nt = next p in
  let name =
    match nt.tok with
    | Name n when is_upper_name n && not (String.contains n '.') -> n
    | _ -> err nt.pos "E0288" "a type name starts with an uppercase letter"
  in
  let params = type_params p in
  expect_sym_ p ":" "`:` after the type name";
  let ctor () =
    (match tk p with
     | Sym "|" -> advance p
     | t ->
       err (pos p) "E0298"
         (sf "write `|` before every constructor of a type, also the first one (`type %s: | %s ...`)" name (tok_text t)));
    let ct = next p in
    match ct.tok with
    | Name c when is_upper_name c && not (String.contains c '.') ->
      let bang () = if tk p = Sym "!" then (advance p; true) else false in
      let rec go fs ss =
        match (tk p, tk_at p 1) with
        | Sym "(", Name f when is_lower_start f && tk_at p 2 <> Sym ")" && tk_at p 2 <> Sym "->" ->
          advance p;
          let ft = next p in
          let b = bang () in
          let ty = if b then parse_tatom p else parse_type p in
          if tk p <> Sym ")" && b then
            err (pos p) "E0392"
              (sf "after `!` comes one type; wrap an applied type in parentheses: `(%s !(List Num))`" f);
          expect_sym_ p ")" "`)`";
          go (FNamed (f, ft.pos, ty) :: fs) (b :: ss)
        | Sym "!", _ ->
          let bt = next p in
          if not (tatom_start p) then err bt.pos "E0391" "write a type after `!` (`!Num`, `!(List Num)`)";
          let t = parse_tatom p in
          go (FPos t :: fs) (true :: ss)
        | _ ->
          if tatom_start p then let t = parse_tatom p in go (FPos t :: fs) (false :: ss)
          else { cn = c; cpos = ct.pos; cfields = List.rev fs; cstrict = List.rev ss }
      in
      go [] []
    | _ -> err ct.pos "E0291" "a constructor name starts with an uppercase letter"
  in
  let c0 = ctor () in
  let ctors = c0 :: many (fun () -> tk p = Sym "|") ctor in
  let derive = ref [] and dep = ref None in
  let rec go () =
    match tk p with
    | Kw "derive" ->
      let dt = next p in
      let names =
        many
          (fun () -> match tk p with Name _ -> true | _ -> false)
          (fun () -> let t = next p in ((match t.tok with Name s -> s | _ -> ""), t.pos))
      in
      if names = [] then err dt.pos "E0292" "write the names to derive after `derive`";
      derive := !derive @ names;
      go ()
    | Kw "deprecated" ->
      if !dep <> None then err (pos p) "E0293" "`deprecated` is written twice";
      dep := deprecation p;
      go ()
    | _ -> ()
  in
  go ();
  { tname = name; tpos = nt.pos; params; ctors; derive = !derive; tdep = !dep }

let rec parse_expr p : expr =
  let rec go l =
    if tk p = Name "|>" then begin
      let t = next p in
      let r = parse_app p in
      go (EApp (EVar ("|>", t.pos), [ l; r ], t.pos))
    end
    else l
  in
  go (parse_app p)

and parse_app p =
  if prefix_start p then parse_prefix p
  else begin
    let head =
      match tk p with
      | Name "|>" -> let t = next p in EVar ("|>", t.pos)
      | Kw "resume" ->
        let t = next p in
        if not (atom_start p) then
          err t.pos "E0374" "write the value to resume with after `resume` (`resume v`)";
        let a = parse_atom p in
        EResume (a, t.pos)
      | _ -> if atom_start p then parse_atom p else expected p "an expression"
    in
    let rec go head args =
      if atom_start p then let a = parse_atom p in go head (a :: args)
      else
        match tk p with
        | Sym "@" -> (
          let at = next p in
          let ty = parse_tatom p in
          match args with
          | a :: rest -> go head (EAt (a, ty, at.pos) :: rest)
          | [] -> go (EAt (head, ty, at.pos)) [])
        | _ -> if prefix_start p then let a = parse_prefix p in (head, a :: args) else (head, args)
    in
    match go head [] with
    | head, [] -> head
    | head, args -> EApp (head, List.rev args, expr_pos head)
  end

and parse_prefix p =
  let t = peek p in
  match t.tok with
  | Sym "\\" ->
    advance p;
    let rec params acc =
      match tk p with
      | Sym "." -> advance p; List.rev acc
      | Sym "->" ->
        err (pos p) "E0373"
          "write `.` after the parameters of a lambda (`\\x y. body`); `->` is used in types and `case` arms"
      | Name "_" -> let q = (next p).pos in params (QWild q :: acc)
      | Name n when is_lower_start n && not (String.contains n '.') -> let q = (next p).pos in params (QName (n, q) :: acc)
      | Sym "(" -> (
        match (tk_at p 1, tk_at p 2) with
        | Name n, t2 when is_lower_start n && t2 <> Sym ")" && not (String.contains n '.') ->
          advance p;
          let np = (next p).pos in
          let ty = parse_type p in
          expect_sym_ p ")" "`)`";
          params (QTyped (n, np, ty) :: acc)
        | _ -> let q = parse_patom p in params (QPat q :: acc))
      | Name n when is_upper_name n ->
        err (pos p) "E0269"
          (sf "a lambda parameter cannot be the constructor `%s` (destructure with `\\(%s ...)`)" n n)
      | _ -> expected p "a parameter or `.`"
    in
    let ps = params [] in
    if ps = [] then err t.pos "E0270" "a lambda needs at least one parameter";
    let body = parse_expr p in
    ELam (ps, body, t.pos)
  | Kw "case" ->
    advance p;
    let scrut = parse_expr p in
    let arm () =
      let bar = next p in
      let p0 = parse_pat p in
      let pats = p0 :: many (fun () -> tk p = Sym "|") (fun () -> advance p; parse_pat p) in
      let guard = if tk p = Kw "if" then (advance p; Some (parse_expr p)) else None in
      expect_sym_ p "->" "`->` after the pattern";
      let body = parse_expr p in
      { pats; guard; body; apos = bar.pos }
    in
    let arms = many (fun () -> tk p = Sym "|") arm in
    if arms = [] then err t.pos "E0271" "`case` needs at least one arm `| pattern -> expression`";
    ECase (scrut, arms, t.pos)
  | Kw "do" ->
    advance p;
    expect_sym_ p "{" "`{` after `do`";
    let stmts = parse_lines p (fun () -> parse_stmt p) in
    if stmts = [] then err t.pos "E0272" "`do { }` is empty";
    EDo (stmts, t.pos)
  | Kw "handle" ->
    advance p;
    let comp = parse_expr p in
    let arm () =
      let bar = next p in
      let op, op_pos =
        match tk p with
        | Name n when n = "pure" || (String.contains n '.' && not (is_upper_name n)) -> let q = (next p).pos in (n, q)
        | _ -> err (pos p) "E0375" "an arm of `handle` starts with an operation `Effect.op` or `pure`"
      in
      let hpats = many (fun () -> pat_start p) (fun () -> parse_patom p) in
      expect_sym_ p "->" "`->` after the patterns";
      let hbody = parse_expr p in
      { op; op_pos; hpats; hbody; hpos = bar.pos }
    in
    let arms = many (fun () -> tk p = Sym "|") arm in
    if arms = [] then err t.pos "E0376" "`handle` needs at least one arm `| Effect.op patterns -> expression`";
    EHandle (comp, arms, t.pos)
  | Kw "extern" -> (
    advance p;
    let a = next p in
    let b = next p in
    match (a.tok, b.tok) with
    | Str file, Str fn -> EExtern (file, fn, t.pos)
    | _ -> err t.pos "E0273" "write `extern \"module.wasm\" \"function\"`")
  | _ -> expected p "an expression"

and parse_stmt p =
  match (tk p, tk_at p 1) with
  | Name n, Sym "<-" when is_lower_start n ->
    let t = next p in
    advance p;
    let e = parse_expr p in
    SBind (n, t.pos, e)
  | Name n, Sym ":" when is_lower_start n ->
    let t = next p in
    advance p;
    if classify_is_ann p p.i then let ty = parse_type p in SAnn (n, t.pos, ty)
    else let e = parse_expr p in SLet (n, t.pos, e)
  | Sym "(", _ when destr_ahead p ->
    let t = peek p in
    let q = parse_patom p in
    expect_sym_ p ":" "`:`";
    let e = parse_expr p in
    SDestr (q, e, t.pos)
  | Name n, Sym ":" when is_upper_name n ->
    err (pos p) "E0355"
      "a namespace can only be bound directly inside a file or a namespace (not inside `{ }` or `do { }`)"
  | _ -> SExpr (parse_expr p)

and parse_atom p : expr =
  let t = peek p in
  match t.tok with
  | Name n when n <> "" && Numlit.is_dec n.[0] ->
    err t.pos "E0115" (sf "`%s`: the version form can only be the value of `spec` in `project { }`" n)
  | Name n -> advance p; EVar (n, t.pos)
  | NumT q -> advance p; ENum (NNum q, t.pos)
  | FloatT f -> advance p; ENum (NFloat f, t.pos)
  | Str x -> advance p; EStr (x, t.pos)
  | Interp parts ->
    advance p;
    EInterp
      ( List.map
          (function
            | PText x -> IText x
            | PCode (ts, off) ->
              let sub = { p with toks = ts; i = 0 } in
              let e = parse_expr sub in
              if tk sub <> Eof then expected sub "`)` (an interpolation `\\( )` holds one expression)";
              ICode (e, { t.pos with off }))
          parts,
        t.pos )
  | Sym "(" ->
    advance p;
    if tk p = Sym ")" then err t.pos "E0274" "`()` is not a value (the unit value is `Unit`)";
    let e = parse_expr p in
    (match tk p with
     | Sym ")" -> advance p
     | tok ->
       err t.pos "E0125"
         (sf "this `(` is not closed: expected `)`, but found `%s` on line %d" (tok_text tok) (line (pos p))));
    EParen (e, t.pos)
  | Sym "[" -> (
    advance p;
    match elems p "]" with
    | [ (ERange _ as r) ] -> r
    | items -> EList (items, t.pos))
  | Sym "%{" ->
    advance p;
    let items = elems p "}" in
    EMap (items, t.pos)
  | Sym "{" ->
    advance p;
    let items, last = parse_block_body p t.pos in
    EBlock (items, last, t.pos)
  | Sym "#record(" ->
    advance p;
    let c, cp = ctor_name p "#record(" in
    let fs = field_list p in
    ERecord (c, cp, fs, t.pos)
  | Sym "#copy(" ->
    advance p;
    let c, cp = ctor_name p "#copy(" in
    if not (atom_start p) then expected p "the value to copy";
    let v = parse_atom p in
    let fs = field_list p in
    ECopy (c, cp, v, fs, t.pos)
  | Sym "#re(" -> (
    advance p;
    let x = next p in
    match x.tok with
    | Str s -> expect_sym_ p ")" "`)`"; ERe (s, x.pos, t.pos)
    | _ -> err t.pos "E0275" "`#re( )` takes exactly one string literal without `\\( )`")
  | _ -> expected p "an expression"

and elems p close =
  let rec go out =
    match tk p with
    | Sym c when c = close -> advance p; List.rev out
    | Sym ((".." | "..=") as r) when close = "]" -> (
      let rt = next p in
      match out with
      | [ a ] ->
        if not (atom_start p) then err rt.pos "E0377" "a range needs its end: `[a .. b]` or `[a ..= b]`";
        let b = parse_atom p in
        if tk p <> Sym "]" then err (pos p) "E0378" "a range `[a .. b]` has exactly two ends";
        advance p;
        [ ERange (a, b, r = "..=", rt.pos) ]
      | _ -> err rt.pos "E0378" "a range `[a .. b]` has exactly two ends")
    | _ ->
      if prefix_start p then let e = parse_prefix p in go (e :: out)
      else if atom_start p then let e = parse_atom p in go (e :: out)
      else expected p (sf "an element or `%s`" close)
  in
  go []

and field_list p =
  let rec go out =
    match tk p with
    | Sym ")" -> advance p; List.rev out
    | Sym "(" -> (
      advance p;
      match tk p with
      | Name f when is_lower_start f ->
        let fp = (next p).pos in
        let e = parse_expr p in
        expect_sym_ p ")" "`)`";
        go ((f, fp, e) :: out)
      | _ -> err (pos p) "E0277" "write a field as `(name expression)`")
    | _ -> expected p "`(field expression)` or `)`"
  in
  go []

and parse_block_body p at =
  match List.rev (parse_lines p (fun () -> parse_item ~block:true p)) with
  | [] -> err at "E0278" "`{ }` is empty (it needs an expression as its last item)"
  | IExpr e :: rest -> (List.rev rest, e)
  | _ -> err at "E0279" "the last item of `{ }` must be an expression, not a binding"

(* ---------------- bindings ---------------- *)

and parse_item ?(block = false) p : item =
  if tk p = Kw "deprecated" then
    err (pos p) "E0295"
      "an item cannot start with `deprecated` (write `deprecated \"...\"` before the `,` of a binding or a type definition)";
  let t = peek p in
  match (t.tok, tk_at p 1) with
  | Name "ns", Name n when is_upper_name n ->
    err t.pos "E0299" (sf "`ns` is not part of Ranuncula 0.16 (bind a namespace with `%s: { ... },`)" n)
  | Name name, Sym ":" when is_upper_name name && not (String.contains name '.') -> (
    advance p;
    advance p;
    match tk p with
    | Sym "{" ->
      advance p;
      let items = parse_lines p (fun () -> parse_item p) in
      INs (name, t.pos, items)
    | Name target when is_upper_name target && (match tk_at p 1 with Comma | Sym "}" | Eof -> true | _ -> false) ->
      let tp = (next p).pos in
      INsAlias (name, t.pos, target, tp)
    | _ ->
      err (pos p) "E0388"
        (sf "`%s: ...`: a name starting with an uppercase letter binds a namespace (`%s: { ... }`) or an alias of a namespace (`%s: Full.Name`); types are defined with `type`"
           name name name))
  | Kw "project", _ ->
    advance p;
    expect_sym_ p "{" "`{` after `project`";
    let entry () =
      match (tk p, tk_at p 1) with
      | Name key, Sym ":" -> (
        let kt = next p in
        advance p;
        let vt = next p in
        match vt.tok with
        | Sym "[" ->
          let rec go l =
            let x = next p in
            match x.tok with
            | Str s -> go ((s, x.pos) :: l)
            | Sym "]" -> List.rev l
            | _ -> err x.pos "E0287" "invalid value in `project { }`"
          in
          { key; kpos = kt.pos; value = ""; vpos = vt.pos; list = Some (go []) }
        | Name _ | NumT _ | FloatT _ ->
          { key; kpos = kt.pos; value = Source.slice vt.pos.src vt.pos.off vt.stop; vpos = vt.pos; list = None }
        | _ -> err vt.pos "E0287" "invalid value in `project { }`")
      | _ -> expected p "`key: value` in `project { }`"
    in
    let entries = parse_lines p entry in
    IProject (entries, t.pos)
  | Kw "type", _ -> IType (parse_type_def p)
  | Kw "effect", _ ->
    advance p;
    let nt = next p in
    let ename =
      match nt.tok with
      | Name n when is_upper_name n && not (String.contains n '.') -> n
      | _ -> err nt.pos "E0379" "an effect name starts with an uppercase letter and has no `.`"
    in
    let eparams = type_params p in
    expect_sym_ p "{" "`{` after the effect name";
    let op () =
      match (tk p, tk_at p 1) with
      | Name op, Sym ":" when is_lower_start op && not (String.contains op '.') ->
        let ot = next p in
        advance p;
        let ty = parse_type p in
        (op, ot.pos, ty)
      | _ -> expected p "an operation `name: type` in `effect { }`"
    in
    let ops = parse_lines p op in
    IEffect { ename; epos = nt.pos; eparams; ops }
  | Kw "alias", _ ->
    advance p;
    let nt = next p in
    let name =
      match nt.tok with
      | Name n when is_upper_name n -> n
      | _ -> err nt.pos "E0288" "a type name starts with an uppercase letter"
    in
    let params = type_params p in
    expect_sym_ p ":" "`:`";
    let ty = parse_type p in
    let dep = deprecation p in
    IAlias (name, nt.pos, params, ty, dep)
  | Name n, Sym "@" ->
    advance p;
    if is_upper_name n then
      err t.pos "E0282"
        (sf "`%s`: a binding name must not start with an uppercase letter (types are defined with `type`)" n);
    advance p;
    let ty0 = parse_tatom p in
    let more = many (fun () -> tk p = Sym "@") (fun () -> advance p; parse_tatom p) in
    let ty = if more = [] then ty0 else TApp (TName ("#ats", t.pos), ty0 :: more, t.pos) in
    expect_sym_ p ":" "`:` after the implementation's type";
    let e = parse_expr p in
    IImpl (n, t.pos, ty, e)
  | Name n, Sym ":" ->
    advance p;
    binding_name p t n;
    advance p;
    if classify_is_ann p p.i then begin
      let ty = parse_type p in
      (match tk p with
       | NumT _ | FloatT _ | Str _ | Interp _ | Sym ("[" | "%{" | "#record(" | "#copy(" | "#re(" | "\\") ->
         let head = match ty with TName (h, _) | TApp (TName (h, _), _, _) -> h | _ -> "" in
         err (pos p) "E0296"
           (sf "`%s: %s ...` is read as a type annotation, because its right side starts with the type name `%s`, and a type cannot contain what follows"
              n head head)
       | _ -> ());
      let cons = parse_where p in
      let dep = deprecation p in
      IAnn (n, t.pos, ty, cons, dep)
    end
    else begin
      let e = parse_expr p in
      let dep = deprecation p in
      IValue (n, t.pos, e, dep)
    end
  | Sym "(", _ when destr_ahead p ->
    let q = parse_patom p in
    expect_sym_ p ":" "`:`";
    let e = parse_expr p in
    IDestr (q, e, t.pos)
  | _ ->
    if not block then begin
      match t.tok with
      | Name n when is_upper_name n ->
        err t.pos "E0289"
          (sf "expected a binding; `%s` starts with an uppercase letter (types are defined with `type`)" n)
      | Kw k when tk_at p 1 = Sym ":" -> err t.pos "E0297" (sf "`%s` is a reserved word and cannot be a name" k)
      | _ -> err t.pos "E0290" "expected a binding `name: value` (an expression cannot stand alone here)"
    end;
    IExpr (parse_expr p)

(* a whole source: items, each ending with `,` *)
let parse_source ?(internal = false) ?(exprs = false) toks types : item list =
  check_bangs toks;
  let p = { toks; types; internal; i = 0 } in
  let unmatched () = err (pos p) "E0294" "this `}` has no matching `{`" in
  let rec go items =
    no_extra_comma p;
    match tk p with
    | Eof -> List.rev items
    | Sym "}" -> unmatched ()
    | _ ->
      let x =
        with_comma_hint p (fun () ->
            let x = parse_item ~block:exprs p in
            if tk p = Sym "}" then unmatched ();
            expect_comma p;
            x)
      in
      go (x :: items)
  in
  go []

(* the type of a built-in (Prim_sigs) *)
let parse_type_text src : ty =
  parse_type { toks = Lexer.tokenize ~internal:true src; types = Type_names.create (); internal = true; i = 0 }
