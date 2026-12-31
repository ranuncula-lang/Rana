(* The sugars of the name resolution stage: case (with the missing and unreachable arms), destructuring, `#record(`
   and `#copy(`. A `case` becomes applications of the value to its arms. *)
open Base
open Fcore

(* patterns of the expansion. PView matches the value computed from the scrutinee (back-mode list patterns) *)
type xpat =
  | PWild
  | PVar of string * pos
  | PLit of e
  | PCon of ctor_entry * xpat list
  | PView of (string -> e) * xpat

let build_ctor_tbl c =
  Hashtbl.reset c.ctor_tbl;
  Hashtbl.iter
    (fun _ (info : Desugar.sum_info) ->
      List.iteri
        (fun index (full, fs, cfields) ->
          Hashtbl.replace c.ctor_tbl full
            { full; short = last_part full; tinfo = info; index; carity = List.length fs; cfields })
        info.ctors)
    c.ds.sum_table

(* look up name as a constructor, ignoring bindings inside expressions *)
let lookup_ctor ?pos c name =
  if has_prefix prelude_prefix name then Hashtbl.find_opt c.ctor_tbl (drop_prefix prelude_prefix name)
  else
    match c.cur_ns with
    | None -> Hashtbl.find_opt c.ctor_tbl name
    | Some cur -> (
      let when_ ok x = match x with Some e when ok e.tinfo.path -> x | _ -> None in
      match
        lookup_name ?pos c (fun ns n -> if Hashtbl.mem c.ns_names (ns.npath, n) then Some () else None) cur name
      with
      | Some (f, _, _) ->
        when_ (fun p -> p <> None) (Hashtbl.find_opt c.ctor_tbl (full_name f.npath (last_part name)))
      | None ->
        if has_prefix root_prefix name || hidden_initial c name then None
        else when_ (fun p -> p = None) (Hashtbl.find_opt c.ctor_tbl name))

let prefix_of (i : Desugar.sum_info) = if i.path = None then prelude_prefix else root_prefix
let ctor_ref x p = Var (prefix_of x.tinfo ^ x.full, p)

let type_ref (info : Desugar.sum_info) p =
  let t = Var (prefix_of info ^ info.full, p) in
  if info.nparams = 0 then t else App (t, Desugar.holes info.nparams p, p)

let fresh c base = c.fresh_counter <- c.fresh_counter + 1; sf "#%s%d" base c.fresh_counter

(* a hook: the quoted form of a text (Show) *)
let quote : (string -> string) ref = ref (fun s -> "\"" ^ s ^ "\"")

let rec pat_text ?(top = true) = function
  | PWild | PVar _ | PView _ -> "_"
  | PLit (Num (NNum q, _)) -> Num.show q
  | PLit (Num (NFloat f, _)) -> Float_text.repr f
  | PLit (Str (s, _)) -> !quote s
  | PLit _ -> "?"
  | PCon (c, []) -> if c.short = "Nil" && c.tinfo.path = None then "[]" else c.short
  | PCon (c, ps) ->
    let t = String.concat " " (c.short :: List.map (pat_text ~top:false) ps) in
    if top then t else "(" ^ t ^ ")"

let prelude_ctor c n =
  match Hashtbl.find_opt c.ctor_tbl n with Some e -> e | None -> Diag.internal (n ^ " is missing")

let int_lit k p = Num (NNum (Value.Int k), p)

let rec conv_pat c locals = function
  | FWild _ -> PWild
  | FVar (n, vp) -> PVar (n, vp)
  | FLit e -> PLit e
  | FCon (n, np, args) -> conv_ctor_pat c locals n np args
  | FList (front, rest, [], _) ->
    let tail =
      match rest with
      | None -> PCon (prelude_ctor c "Nil", []) | Some ("_", _) -> PWild | Some (r, rp) -> PVar (r, rp)
    in
    let front = List.map (conv_pat c locals) front in
    List.fold_right (fun x acc -> PCon (prelude_ctor c "Cons", [ x; acc ])) front tail
  | FList (front, rest, back, lp) ->
    let m = List.length back in
    if m > c.back_max then c.back_max <- m;
    let bi = c.back_name in
    let rest = match rest with Some r -> r | None -> ("_", lp) in
    let front = conv_pat c locals (FList (front, Some rest, [], lp)) in
    let back = conv_pat c locals (FList (back, None, [], lp)) in
    let view scrut =
      App (Var (prelude_prefix ^ "#List.back-split", lp), [ int_lit m lp; Var (bi, lp); Var (scrut, lp) ], lp)
    in
    PView (view, PCon (prelude_ctor c "Some", [ PCon (prelude_ctor c "Pair", [ front; back ]) ]))

and conv_ctor_pat c locals n p args =
  match if List.mem n locals then None else lookup_ctor ~pos:p c n with
  | None -> err p "E0491" (sf "`%s` in the pattern is not a constructor" (strip_root n))
  | Some x -> (
    let is_field = function FAField _ -> true | _ -> false in
    let named = List.exists (function FAField (_, _, Some _) -> true | _ -> false) args in
    match x.cfields with
    | Some fs when args <> [] && List.for_all is_field args ->
      let seen = ref [] in
      let given =
        List.map
          (function
            | FAField (f, fp, sub) ->
              if not (List.mem f fs) then err fp "E0487" (sf "the constructor `%s` has no field `%s`" x.short f);
              if List.mem f !seen then err fp "E0489" (sf "the field `%s` appears twice in the pattern" f);
              seen := f :: !seen;
              (f, match sub with None -> PVar (f, fp) | Some q -> conv_pat c locals q)
            | FAPat _ -> Diag.internal "field pattern")
          args
      in
      PCon (x, List.map (fun f -> Option.value (List.assoc_opt f given) ~default:PWild) fs)
    | Some _ when named || List.exists is_field args ->
      err p "E0488"
        (sf "named and positional fields cannot be mixed in a pattern for the constructor `%s`" x.short)
    | _ ->
      if named then err p "E0503" (sf "the constructor `%s` has no named fields" x.short);
      let ps = List.map (function FAPat q -> conv_pat c locals q | FAField (f, fp, _) -> PVar (f, fp)) args in
      if List.length ps <> x.carity then
        err p "E0481" (sf "the constructor `%s` has %d fields (the pattern has %d)" x.short x.carity (List.length ps));
      PCon (x, ps))

let rec pat_vars = function
  | PVar (n, vp) -> [ (n, vp) ]
  | PCon (_, ps) -> List.concat_map pat_vars ps
  | PView (_, q) -> pat_vars q
  | _ -> []

let check_dup_vars pat =
  ignore
    (List.fold_left
       (fun seen (n, p) ->
         if List.mem n seen then err p "E0494" (sf "the variable `%s` is used twice in one pattern" n);
         n :: seen)
       [] (pat_vars pat))

(* ---- missing and unreachable arms (by pattern matrices) ---- *)
let lit_eq a b =
  match (a, b) with
  | Num (NNum x, _), Num (NNum y, _) -> Num.equal x y
  | Num (NFloat x, _), Num (NFloat y, _) -> x = y
  | Str (x, _), Str (y, _) -> x = y
  | _ -> false

let wild_like = function PWild | PVar _ -> true | _ -> false
let wilds n = List.init n (fun _ -> PWild)

let specialize_ctor x rows =
  List.filter_map
    (function
      | PCon (d, ps) :: rest -> if d.index = x.index && d.tinfo.full = x.tinfo.full then Some (ps @ rest) else None
      | p :: rest when wild_like p -> Some (wilds x.carity @ rest)
      | _ -> None)
    rows

let specialize_lit l rows =
  List.filter_map
    (function
      | PLit m :: rest -> if lit_eq l m then Some rest else None
      | p :: rest when wild_like p -> Some rest
      | _ -> None)
    rows

let default_rows rows = List.filter_map (function p :: rest when wild_like p -> Some rest | _ -> None) rows

let head_ctors p rows =
  let cs = List.filter_map (function PCon (x, _) :: _ -> Some x | _ -> None) rows in
  let has_lit = List.exists (function PLit _ :: _ -> true | _ -> false) rows in
  if cs <> [] && has_lit then err p "E0496" "constructors and literals are mixed in the same position";
  (match cs with
   | x :: rest ->
     List.iter
       (fun d ->
         if d.tinfo.full <> x.tinfo.full then
           err p "E0495"
             (sf "constructors of different types, `%s` and `%s`, appear in the same position" x.short d.short))
       rest
   | [] -> ());
  cs

let all_ctors_of c x = List.filter_map (fun (n, _, _) -> Hashtbl.find_opt c.ctor_tbl n) x.tinfo.ctors
let pat_step_limit = 50000

let tick c p =
  c.pat_steps <- c.pat_steps + 1;
  if c.pat_steps > pat_step_limit then
    err p "E0624" "implementation limit: `case` is too complex to check for missing or unreachable arms"

(* every constructor of the type is among cs *)
let complete all cs = List.for_all (fun a -> List.exists (fun x -> x.index = a.index) cs) all

let rec useful c p rows q =
  tick c p;
  match q with
  | [] -> rows = []
  | PCon (x, ps) :: rest -> useful c p (specialize_ctor x rows) (ps @ rest)
  | PLit l :: rest -> useful c p (specialize_lit l rows) rest
  | _ :: rest -> (
    match head_ctors p rows with
    | x :: _ as cs ->
      let all = all_ctors_of c x in
      if complete all cs then
        List.exists (fun a -> useful c p (specialize_ctor a rows) (wilds a.carity @ rest)) all
      else useful c p (default_rows rows) rest
    | [] -> useful c p (default_rows rows) rest)

let rec split_at n l =
  if n = 0 then ([], l) else match l with x :: r -> let a, b = split_at (n - 1) r in (x :: a, b) | [] -> ([], [])

let rec missing c p rows n =
  tick c p;
  if n = 0 then if rows = [] then Some [] else None
  else
    match head_ctors p rows with
    | x :: _ as cs ->
      let all = all_ctors_of c x in
      if complete all cs then
        List.find_map
          (fun a ->
            Option.map
              (fun w -> let args, rest = split_at a.carity w in PCon (a, args) :: rest)
              (missing c p (specialize_ctor a rows) (a.carity + n - 1)))
          all
      else
        Option.map
          (fun w ->
            let absent = List.find (fun a -> not (List.exists (fun x -> x.index = a.index) cs)) all in
            PCon (absent, wilds absent.carity) :: w)
          (missing c p (default_rows rows) (n - 1))
    | [] -> Option.map (fun w -> PWild :: w) (missing c p (default_rows rows) (n - 1))

(* the part of a pattern used for the missing/unreachable analysis *)
let rec cover c = function
  | PView (_, PCon (_, [ PCon (_, [ front; back ]) ])) ->
    let rec elems = function PCon (x, [ h; t ]) when x.short = "Cons" -> h :: elems t | _ -> [] in
    let all = elems front @ elems back in
    if List.for_all wild_like all then
      Some (List.fold_right (fun _ acc -> PCon (prelude_ctor c "Cons", [ PWild; acc ])) all PWild)
    else None
  | PView _ -> None
  | PCon (x, ps) ->
    let cs = List.map (cover c) ps in
    if List.for_all Option.is_some cs then Some (PCon (x, List.map Option.get cs)) else None
  | p -> Some p

(* ---- expansion ---- *)
let arg k p = Var (sf "#s%d" k, p)

(* an expression matching the value of name scrut against pat: success on a match, the name fail otherwise *)
let rec match_code c scrut pat success fail p =
  match pat with
  | PWild -> success
  | PVar (n, vp) -> Bind (n, Var (scrut, vp), success, vp)
  | PLit l ->
    let q = fresh c "q" in
    Bind
      ( q, App (Var ("#prelude.=", p), [ Var (scrut, p); l ], p), App (Var (q, p), [ success; Var (fail, p) ], p), p )
  | PView (view, q) ->
    let tmp = fresh c "w" in
    Bind (tmp, view scrut, match_code c tmp q success fail p, p)
  | PCon (x, ps) ->
    let arms =
      List.map
        (fun a ->
          if a.index <> x.index then if a.carity = 0 then Var (fail, p) else SLam (a.carity, Var (fail, p), p)
          else if a.carity = 0 then success
          else begin
            let named = List.map (fun q -> (fresh c "m", q)) ps in
            let inner = List.fold_right (fun (n, q) acc -> match_code c n q acc fail p) named success in
            let body =
              List.fold_right
                (fun (i, (nm, sub)) acc ->
                  let v = arg (i + 1) p in
                  match sub with
                  | PCon (sc, _) -> LetRec ([ (nm, p, Some (type_ref sc.tinfo p), v) ], acc, p)
                  | _ -> Bind (nm, v, acc, p))
                (List.mapi (fun i x -> (i, x)) named)
                inner
            in
            SLam (a.carity, body, p)
          end)
        (all_ctors_of c x)
    in
    App (Var (scrut, p), arms, p)

let first_ctor c = function PCon (x, _) -> Some x | PView _ -> Some (prelude_ctor c "Cons") | _ -> None

(* bind the analyzed value v to a name and annotate it with the type of its constructors *)
let bind_scrut c v ctor body_of p =
  let x = fresh c "c" in
  let body = body_of x in
  match ctor with
  | Some x1 -> LetRec ([ (x, p, Some (type_ref x1.tinfo p), v) ], body, p)
  | None -> Bind (x, v, body, p)

(* mark the places of a right side checked against an annotation with (has ...) *)
let coerce_sites e0 =
  let pre n = prelude_prefix ^ n in
  let wrap e = let p = pos e in App (Var ("#coerce", p), [ e ], p) in
  let rec go e =
    match e with
    | Lam (ts, b, p) -> Lam (ts, go b, p)
    | SLam (n, b, p) -> SLam (n, go b, p)
    | Bind (n, r, b, p) -> Bind (n, r, go b, p)
    | LetRec (es, b, p) -> LetRec (es, go b, p)
    | Destr (pt, r, b, p) -> Destr (pt, r, go b, p)
    | Case (v, arms, p) -> Case (v, List.map (fun a -> { a with fbody = go a.fbody }) arms, p)
    | App (Var (n, fp), [ (Lam _ as k); m ], p) when n = pre "then" -> App (Var (n, fp), [ go k; wrap m ], p)
    | App (Var (n, fp), [ x; _ ], _) when n = pre "Cons" && fp.off = (pos x).off -> list e
    | App (Var (n, _), [ _ ], _) when n = pre "#List.concat" -> list e
    | App (Var (n, fp), [ l ], p) when n = pre "Map.of" -> App (Var (n, fp), [ list l ], p)
    | Var (n, _) when n = pre "Nil" -> e
    | e -> wrap e
  and list = function
    | App (Var (n, fp), [ x; rest ], p) when n = pre "Cons" ->
      let x1 = match go x with App (Var ("#coerce", _), _, _) as w -> w | x2 -> wrap x2 in
      App (Var (n, fp), [ x1; list rest ], p)
    | App (Var (n, fp), [ l ], p) when n = pre "#List.concat" -> App (Var (n, fp), [ chunks l ], p)
    | e -> e
  and chunks = function
    | App (Var (n, fp), [ x; rest ], p) when n = pre "Cons" -> App (Var (n, fp), [ list x; chunks rest ], p)
    | e -> e
  in
  go e0

let rec has_in_type_expr = function
  | App (Var ("#has", _), _, _) -> true
  | App (f, args, _) -> has_in_type_expr f || List.exists has_in_type_expr args
  | _ -> false

let indexed l = List.mapi (fun i x -> (i, x)) l

let rec nexp c locals e =
  match e with
  | Var _ | Num _ | Str _ -> e
  | App ((Lam ([ ty ], Var ("%1", _), _) as f), [ x ], p) when has_in_type_expr ty ->
    App (nexp c locals f, [ nexp c locals (coerce_sites x) ], p)
  | App (f, args, p) -> let f = nexp c locals f in App (f, List.map (nexp c locals) args, p)
  | Lam (ts, body, p) -> Lam (ts, nexp c locals body, p)
  | SLam (n, body, p) -> SLam (n, nexp c locals body, p)
  | Bind (n, rhs, body, p) ->
    let l = n :: locals in
    let rhs = nexp c l rhs in
    Bind (n, rhs, nexp c l body, p)
  | LetRec (entries, body, p) ->
    let l = List.map (fun (n, _, _, _) -> n) entries @ locals in
    let entries =
      List.map
        (fun (n, np, a, rhs) ->
          let rhs = match a with Some t when has_in_type_expr t -> coerce_sites rhs | _ -> rhs in
          (n, np, a, nexp c l rhs))
        entries
    in
    LetRec (entries, nexp c l body, p)
  | At (x, t, p) -> At (nexp c locals x, t, p)
  | Case (v, arms, p) -> let v = nexp c locals v in expand_case c locals v arms p
  | Destr (pat, rhs, body, p) -> let rhs = nexp c locals rhs in expand_destr c locals pat rhs body p
  | Handle (x, arms, p) ->
    let x = nexp c locals x in
    Handle (x, List.map (fun a -> { a with ffn = nexp c locals a.ffn }) arms, p)
  | Sugar ("record", items, p) -> expand_new c locals items p
  | Sugar ("copy", items, p) -> expand_copy c locals items p
  | Sugar _ -> Diag.internal "unknown sugar"

and expand_case c locals v arms p =
  let saved_max = c.back_max and saved_name = c.back_name in
  c.back_max <- 0;
  c.back_name <- fresh c "bi";
  let bi = c.back_name in
  let conv =
    List.map
      (fun a ->
        let alts = List.map (conv_pat c locals) a.fpats in
        List.iter check_dup_vars alts;
        let names pt = List.sort compare (List.map fst (pat_vars pt)) in
        let first = names (List.hd alts) in
        List.iter
          (fun q ->
            if names q <> first then
              err a.fpos "E0502"
                (sf "both sides of `|` in a pattern must bind the same names (%s and %s)" (String.concat " " first)
                   (String.concat " " (names q))))
          (List.tl alts);
        (alts, a))
      arms
  in
  let m = c.back_max in
  c.back_max <- saved_max;
  c.back_name <- saved_name;
  c.pat_steps <- 0;
  let rows = ref [] in
  List.iter
    (fun (alts, a) ->
      List.iter
        (fun pt ->
          match cover c pt with
          | Some x ->
            if not (useful c p !rows [ x ]) then
              warn c a.fpos "W0008" "this arm is unreachable (an earlier arm always matches first)";
            if a.fguard = None then rows := !rows @ [ [ x ] ]
          | None -> ())
        alts)
    conv;
  (match missing c p !rows 1 with
   | Some [ PWild ] ->
     err p "E0549" "`case` does not handle every value: add a last arm `| _ -> ...` for the values not listed"
   | Some [ w ] -> err p "E0497" (sf "`case` does not handle the case `%s`" (pat_text w))
   | Some _ -> err p "E0498" "`case` does not handle all cases"
   | None -> ());
  let ctor = List.find_map (fun (alts, _) -> List.find_map (first_ctor c) alts) conv in
  bind_scrut c v ctor
    (fun x ->
      let fails = List.map (fun _ -> fresh c "f") conv in
      let direct =
        match ctor with Some x1 when m = 0 && List.for_all simple_arm conv -> direct_arms c locals x x1 conv p | _ -> None
      in
      match direct with
      | Some e -> e
      | None ->
        let last = List.nth fails (List.length fails - 1) in
        let rec build arms fails =
          match (arms, fails) with
          | [ arm ], [ f ] -> arm_code c locals x arm f
          | arm :: arms, f :: fails ->
            let rest = build arms fails in
            Bind (f, rest, arm_code c locals x arm f, (snd arm).fpos)
          | _ -> Diag.internal "build"
        in
        let code = Bind (last, Var (last, p), build conv fails, p) in
        if m > 0 then
          Bind (bi, App (Var (prelude_prefix ^ "#List.back-info", p), [ int_lit m p; Var (x, p) ], p), code, p)
        else code)
    p

and simple_arm (alts, a) =
  match alts with
  | [ pt ] when a.fguard = None -> ( match pt with PCon (_, ps) -> List.for_all wild_like ps | q -> wild_like q)
  | _ -> false

and arm_code c locals x (alts, a) f =
  let ap = a.fpos in
  let vars = List.sort_uniq compare (List.map fst (pat_vars (List.hd alts))) in
  let inner = vars @ locals in
  let body = nexp c inner a.fbody in
  let guarded call =
    match a.fguard with
    | None -> call
    | Some g ->
      let gn = fresh c "g" in
      LetRec
        ( [ (gn, ap, Some (Var (prelude_prefix ^ "Bool", ap)), nexp c inner g) ],
          App (Var (gn, ap), [ call; Var (f, ap) ], ap), ap )
  in
  match alts with
  | [ pt ] -> match_code c x pt (guarded body) f ap
  | _ ->
    let an = fresh c "a" in
    let nv = List.length vars in
    let fn =
      if nv = 0 then body
      else
        Lam
          ( Desugar.holes nv ap,
            List.fold_right (fun (k, v) acc -> Bind (v, Desugar.pct (k + 1) ap, acc, ap)) (indexed vars) body, ap )
    in
    let call = if nv = 0 then Var (an, ap) else App (Var (an, ap), List.map (fun v -> Var (v, ap)) vars, ap) in
    let rec chain = function
      | [] -> Diag.internal "chain"
      | [ pt ] -> match_code c x pt (guarded call) f ap
      | pt :: rest ->
        let fa = fresh c "f" in
        let rest = chain rest in
        Bind (fa, rest, match_code c x pt (guarded call) fa ap, ap)
    in
    Bind (an, fn, chain alts, ap)

(* arms that only take constructors apart: one application, without failure continuations *)
and direct_arms c locals x x1 conv p =
  let all = all_ctors_of c x1 in
  let choice a =
    List.find_opt
      (fun (alts, _) -> match alts with [ PCon (d, _) ] -> d.index = a.index | [ q ] -> wild_like q | _ -> false)
      conv
  in
  let chosen = List.map choice all in
  if List.mem None (List.map (Option.map ignore) chosen)
     || not (List.for_all (fun arm -> List.exists (function Some a -> a == arm | None -> false) chosen) conv)
  then None
  else begin
    let shared = ref [] in
    let arm_es =
      List.map2
        (fun a ch ->
          let alts, arm = Option.get ch in
          let pt = List.hd alts in
          let vars = List.map fst (pat_vars pt) in
          let body () = nexp c (vars @ locals) arm.fbody in
          let ap = arm.fpos in
          let lam b = if a.carity = 0 then b else SLam (a.carity, b, ap) in
          match pt with
          | PCon (_, ps) ->
            let b = body () in
            lam
              (List.fold_right
                 (fun (k, q) acc -> match q with PVar (n, np) -> Bind (n, arg (k + 1) np, acc, np) | _ -> acc)
                 (indexed ps) b)
          | q ->
            let name =
              match List.find_opt (fun (r, _, _) -> r == arm) !shared with
              | Some (_, n, _) -> n
              | None ->
                let n = fresh c "f" in
                let b = match q with PVar (v1, vp) -> Bind (v1, Var (x, vp), body (), vp) | _ -> body () in
                shared := (arm, n, b) :: !shared;
                n
            in
            lam (Var (name, ap)))
        all chosen
    in
    Some (List.fold_left (fun acc (_, n, b) -> Bind (n, b, acc, p)) (App (Var (x, p), arm_es, p)) (List.rev !shared))
  end

and expand_destr c locals pat rhs body p =
  let pt = conv_pat c locals pat in
  check_dup_vars pt;
  let rec irrefutable = function
    | PLit l ->
      err (pos l) "E0500"
        "a destructuring pattern cannot contain literals (use `case` when the value might not match)"
    | PView _ -> err p "E0504" "a list pattern can fail to match, so it cannot destructure (use `case`)"
    | PCon (x, ps) ->
      let n = List.length x.tinfo.ctors in
      if n <> 1 then
        err p "E0501"
          (sf "the type of the constructor `%s` has %d constructors, so the pattern can fail to match (use `case`)"
             x.short n);
      List.iter irrefutable ps
    | _ -> ()
  in
  irrefutable pt;
  let vars = pat_vars pt in
  bind_scrut c rhs (first_ctor c pt)
    (fun x ->
      let rec only n = function
        | PVar (m, mp) -> if m = n then PVar (m, mp) else PWild
        | PCon (x, ps) -> PCon (x, List.map (only n) ps)
        | q -> q
      in
      let body1 = nexp c (List.map fst vars @ locals) body in
      List.fold_right
        (fun (n, np) acc ->
          let f = fresh c "f" in
          let tmp = fresh c "v" in
          let extract = Bind (f, Var (f, np), match_code c x (only n pt) (Var (n, np)) f np, np) in
          Bind (tmp, extract, Bind (n, Var (tmp, np), acc, np), np))
        vars body1)
    p

and field_items c what locals items =
  List.map
    (function
      | App (Var (f, fp), [ e ], _), true -> (f, (fp, nexp c locals e))
      | e, _ -> err (pos e) "E0511" (sf "write the fields of `#%s(` as `(field expression)`" what))
    items

and named_ctor c what locals (item, _) =
  match item with
  | Var (n, np) -> (
    match if List.mem n locals then None else lookup_ctor ~pos:np c n with
    | Some x -> (
      match x.cfields with
      | Some names -> (x, names, np)
      | None ->
        err np "E0512"
          (sf "`#%s(` can only be used with constructors that have named fields (the fields of `%s` have no names)"
             what x.short))
    | None -> err np "E0513" (sf "`#%s(`: `%s` is not a constructor" what n))
  | e -> err (pos e) "E0514" (sf "`#%s(` must start with a constructor name" what)

and check_fields what x names fields =
  ignore
    (List.fold_left
       (fun seen (f, (fp, _)) ->
         if not (List.mem f names) then err fp "E0487" (sf "the constructor `%s` has no field `%s`" x.short f);
         if List.mem f seen then err fp "E0515" (sf "`#%s(`: the field `%s` is given twice" what f);
         f :: seen)
       [] fields)

and expand_new c locals items p =
  match items with
  | [] -> err p "E0516" "`#record(` needs a constructor name"
  | first :: rest ->
    let x, names, np = named_ctor c "record" locals first in
    let fields = field_items c "record" locals rest in
    check_fields "record" x names fields;
    let args =
      List.map
        (fun f ->
          match List.assoc_opt f fields with
          | Some (_, e) -> e
          | None -> err p "E0517" (sf "`#record(`: the constructor `%s` is missing the field `%s`" x.short f))
        names
    in
    if args = [] then ctor_ref x np else App (ctor_ref x np, args, p)

and expand_copy c locals items p =
  match items with
  | first :: (v, _) :: rest ->
    let x, names, _ = named_ctor c "copy" locals first in
    let fields = field_items c "copy" locals rest in
    check_fields "copy" x names fields;
    let tname = x.tinfo.full in
    List.iter
      (fun (f, (fp, _)) ->
        if Desugar.SS.mem (tname ^ "." ^ f) c.ds.uncommon_fields then
          err fp "E0518"
            (sf
               "the field `%s` is not shared by all constructors of the type (there is no accessor `%s.%s`), so `#copy(` cannot change it"
               f (last_part tname) f))
      fields;
    let v1 = nexp c locals v in
    bind_scrut c v1 (Some x)
      (fun s ->
        let arms =
          List.map
            (fun a ->
              let args =
                List.mapi
                  (fun i f -> match List.assoc_opt f fields with Some (_, e) -> e | None -> arg (i + 1) p)
                  (Option.value a.cfields ~default:[])
              in
              if a.carity = 0 then ctor_ref a p else SLam (a.carity, App (ctor_ref a p, args, p), p))
            (all_ctors_of c x)
        in
        App (Var (s, p), arms, p))
      p
  | _ -> err p "E0519" "write `#copy(` as `#copy(Constructor value (field expression)...)`"
