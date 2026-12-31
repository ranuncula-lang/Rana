(* Lowering the surface syntax into the core syntax. Errors must come in source order, so subterms are lowered with
   explicit `let`s (OCaml does not fix the evaluation order of arguments). *)
open Syntax
open Fcore
module SS = Set.Make (String)

(* a type defined with `type`. path is None for the prelude *)
type sum_info = {
  full : string;
  path : string list option;
  nparams : int;
  ctors : (string * e list * string list option) list;
  strict : bool list list;
}

type xitem =
  | XType of string * e * pos                 (* Sum (Fields ...) or an alias; Lam (Type...) for parameters *)
  | XAnn of string * e * pos * where list     (* annotation without holes *)
  | XDef of string * e * pos
  | XDecl of string * e * pos                 (* annotation with holes *)
  | XImpl of string * e * e * pos * sum_info option
  | XSub of xns
  | XDeprecated of string * pos * string
  | XEffect of string * int * pos

and xns = { nsname : string; nspath : string list; nspos : pos; items : xitem list }

type extern = { ety : e; efile : string; efn : string; efull : string; epos : pos }

(* no closures: this record is part of the prelude's snapshot *)
type t = {
  mutable warnings : Diag.warn list;                   (* reversed *)
  sum_table : (string, sum_info) Hashtbl.t;
  mutable externs : extern list;                       (* reversed *)
  op_keys : (string, int) Hashtbl.t;                   (* operation -> number of arguments *)
  effect_ops : (string, string list) Hashtbl.t;
  mutable user_namespaces : SS.t;
  mutable uncommon_fields : SS.t;
  mutable derived_compare : e list;                    (* kept only if every field type has `compare` *)
  mutable generated : e list;                          (* made from type definitions: not collected as tests *)
  mutable counter : int;
}

let create () =
  { warnings = []; sum_table = Hashtbl.create 64; externs = []; op_keys = Hashtbl.create 16;
    effect_ops = Hashtbl.create 16; user_namespaces = SS.empty; uncommon_fields = SS.empty; derived_compare = [];
    generated = []; counter = 0 }

let sf = Printf.sprintf
let fresh ds base = ds.counter <- ds.counter + 1; sf "#%s%d" base ds.counter
let err p code msg = Diag.syntax p code msg
let warn ds p code msg = ds.warnings <- Diag.warn p code msg :: ds.warnings
let prelude n p = Var ("#prelude." ^ n, p)
let dotted ps = String.concat "." ps
let full_name path n = match path with None | Some [] -> n | Some ps -> dotted (ps @ [ n ])
let holes k p = List.init k (fun _ -> Var ("_", p))
let pct k p = Var ("%" ^ string_of_int k, p)
let ref_name path n p = match path with None -> prelude n p | Some ps -> Var ("#root." ^ dotted (ps @ [ n ]), p)
let tvar k = if k <= 26 then String.make 1 (Char.chr (96 + k)) else "t" ^ string_of_int k

let initial_namespaces =
  SS.of_list
    [ "Num"; "Float"; "Text"; "Bytes"; "Array"; "List"; "Map"; "Set"; "Maybe"; "Result"; "Math"; "Io"; "Path";
      "Random"; "Regex"; "Debug"; "Test"; "Run"; "Pair"; "Rana"; "Http"; "Request"; "Response"; "Json"; "Url"; "Time" ]

(* ---- lists ---- *)
let list_chunk = 64

let rec grouped n l =
  let rec take k l acc =
    match l with x :: r when k > 0 -> take (k - 1) r (x :: acc) | _ -> (List.rev acc, l)
  in
  match l with [] -> [] | _ -> let a, b = take n l [] in a :: grouped n b

let list_of p items =
  let conses p items =
    List.fold_right (fun x acc -> let q = pos x in App (prelude "Cons" q, [ x; acc ], q)) items (prelude "Nil" p)
  in
  if List.compare_length_with items list_chunk <= 0 then conses p items
  else begin
    let rec up = function
      | [ e ] -> e
      | es ->
        up
          (List.map
             (fun g -> let q = pos (List.hd g) in App (prelude "#List.concat" q, [ conses q g ], q))
             (grouped list_chunk es))
    in
    up (List.map (fun g -> conses (pos (List.hd g)) g) (grouped list_chunk items))
  end

(* ---- namespace aliases: alias -> replacement prefix ---- *)
let apply_alias al name =
  match String.index_opt name '.' with
  | Some k when k > 0 -> (
    match List.assoc_opt (String.sub name 0 k) al with
    | Some repl -> repl ^ String.sub name k (String.length name - k)
    | None -> name)
  | _ -> ( match List.assoc_opt name al with Some r -> r | None -> name)

let core_type_names = [ "Type"; "Num"; "Float"; "Text"; "Bytes"; "Array"; "Io"; "Eff" ]

let alias_target ds target p =
  if SS.mem target ds.user_namespaces then "#root." ^ target
  else if SS.mem target initial_namespaces then "#prelude." ^ target
  else
    err p "E0302"
      (sf "the target of the namespace alias, `%s`, is not a namespace (write its full name from the root)" target)

let aliases_of ds items =
  let seen = ref SS.empty in
  List.filter_map
    (function
      | INsAlias (a, ap, target, tp) ->
        if SS.mem a !seen then err ap "E0344" (sf "the alias `%s` is defined twice in the same place" a);
        seen := SS.add a !seen;
        if List.mem a core_type_names then
          Diag.type_err ap "E0508"
            (sf "`%s` is a core type of the language and cannot be the name of a namespace" a);
        if SS.mem a ds.user_namespaces || SS.mem a initial_namespaces then
          warn ds ap "W0006"
            (sf "the alias `%s` hides the namespace with the same name (`%s.x` refers to names through the alias)" a a);
        Some (a, alias_target ds target tp)
      | _ -> None)
    items

(* ---- types ---- *)
let index_of x l =
  let rec go i = function [] -> -1 | y :: r -> if x = y then i else go (i + 1) r in
  go 0 l

let rec lower_ty al params t : e =
  let lo = lower_ty al params in
  match t with
  | TName (n, p) -> Var (apply_alias al n, p)
  | TVar (v, p) -> ( match index_of v params with -1 -> Var (v, p) | k -> pct (k + 1) p)
  | TApp (h, args, p) -> App (lo h, List.map lo args, p)
  | TArrow (a, b, p) -> App (Var ("->", p), [ lo a; lo b ], p)
  | TRow (effs, tail, p) ->
    let tl = match tail with Some (v, vp) -> lo (TVar (v, vp)) | None -> Var ("#closed", p) in
    App (Var ("#row", p), List.map lo effs @ [ tl ], p)
  | THas (names, p) -> App (Var ("#has", p), List.map (fun (n, np) -> Var (apply_alias al n, np)) names, p)

let rec has_hole = function
  | TVar (v, _) -> String.length v > 1 && v.[0] = '_'
  | TName _ | THas _ -> false
  | TApp (h, args, _) -> has_hole h || List.exists has_hole args
  | TArrow (a, b, _) -> has_hole a || has_hole b
  | TRow (effs, _, _) -> List.exists has_hole effs

(* ---- literals ---- *)
let literal_key = function
  | ENum (NNum q, _) -> let s = Num.show q in Some ("i" ^ s, s)
  | ENum (NFloat f, _) when not (Float.is_nan f) -> let s = Float_text.repr f in Some ("f" ^ s, s)
  | EStr (t, _) -> Some ("s" ^ t, "\"" ^ t ^ "\"")
  | _ -> None

(* ---- patterns ---- *)
let rec lower_pat al : pat -> fpat = function
  | PWild p -> FWild p
  | PVar (n, p) -> FVar (n, p)
  | PNum (q, p) -> FLit (Num (q, p))
  | PStr (x, p) -> FLit (Str (x, p))
  | PCon (c, p, args) ->
    FCon
      ( apply_alias al c, p,
        List.map
          (function
            | APat q -> FAPat (lower_pat al q) | AField (f, fp, q) -> FAField (f, fp, Option.map (lower_pat al) q))
          args )
  | PList (front, rest, back, p) -> FList (List.map (lower_pat al) front, rest, List.map (lower_pat al) back, p)

(* the number of `resume` an arm surely runs: branches of `case` count as their maximum; lambdas and inner arms are
   not counted *)
let rec count_resume e =
  let c = count_resume in
  let sum f l = List.fold_left (fun a x -> a + f x) 0 l in
  match e with
  | EResume (v, _) -> 1 + c v
  | ECase (sc, arms, _) ->
    c sc
    + List.fold_left (fun m a -> max m ((match a.guard with Some g -> c g | None -> 0) + c a.body)) 0 arms
  | EHandle (comp, _, _) -> c comp
  | EApp (f, args, _) -> c f + sum c args
  | EBlock (items, last, _) ->
    sum (function IValue (_, _, x, _) | IDestr (_, x, _) | IExpr x -> c x | _ -> 0) items + c last
  | EDo (stmts, _) ->
    sum (function SBind (_, _, x) | SLet (_, _, x) | SDestr (_, x, _) | SExpr x -> c x | SAnn _ -> 0) stmts
  | EParen (x, _) | EAt (x, _, _) -> c x
  | EList (l, _) | EMap (l, _) -> sum c l
  | ERecord (_, _, fs, _) -> sum (fun (_, _, x) -> c x) fs
  | ECopy (_, _, v, fs, _) -> c v + sum (fun (_, _, x) -> c x) fs
  | EInterp (parts, _) -> sum (function ICode (x, _) -> c x | _ -> 0) parts
  | ERange (a, b, _, _) -> c a + c b
  | _ -> 0

(* a hook for the check of `#re("...")` literals: the error of an invalid pattern *)
let regex_error : (string -> string option) ref = ref (fun _ -> None)

(* ---- expressions ---- *)
let rec lower ds ~arm al (e : expr) : e =
  let lo x = lower ds ~arm al x in
  match e with
  | EVar (n, p) -> Var (apply_alias al n, p)
  | ENum (q, p) -> Num (q, p)
  | EStr (x, p) -> Str (x, p)
  | EParen (x, _) -> lo x
  | EInterp (parts, p) -> (
    let pieces =
      List.map
        (function IText x -> Str (x, p) | ICode (x, cp) -> let x = lo x in App (prelude "display" cp, [ x ], cp))
        parts
    in
    match pieces with
    | [] -> Str ("", p)
    | first :: rest -> List.fold_left (fun acc x -> App (prelude "#Text.concat" p, [ acc; x ], p)) first rest)
  | EApp (f, args, p) ->
    let f = lo f in
    let args = List.map lo args in
    App (f, args, p)
  | ELam (params, body, p) -> lower_lambda ds ~arm al params body p
  | EBlock ([], last, p) ->
    warn ds p "W0014" "this `{ }` has no bindings, so it is the same as `( )` (write `( )`)";
    lo last
  | EBlock (items, last, p) -> lower_block ds ~arm al items last p
  | ECase (v, arms, p) ->
    let v = lo v in
    let arms =
      List.map
        (fun (a : arm) ->
          let fpats = List.map (lower_pat al) a.pats in
          let fguard = Option.map lo a.guard in
          let fbody = lo a.body in
          { fpats; fguard; fbody; fpos = a.apos })
        arms
    in
    Case (v, arms, p)
  | EDo (stmts, p) -> lower_do ds ~arm al stmts p
  | EList (items, p) -> list_of p (List.map lo items)
  | EMap (items, p) ->
    if List.length items mod 2 = 1 then
      err p "E0365"
        "`%{ }` has an odd number of elements (write keys and values alternately; wrap an application in parentheses)";
    let seen = ref SS.empty in
    let rec pairs = function
      | k :: v :: rest ->
        (match literal_key k with
         | Some (key, shown) ->
           if SS.mem key !seen then
             err (expr_pos k) "E0304"
               (sf "the key %s appears twice in `%%{ }` (literal keys with the same value are not allowed)" shown);
           seen := SS.add key !seen
         | None -> ());
        let kp = expr_pos k in
        let k = lo k in
        let v = lo v in
        let x = App (prelude "Pair" kp, [ k; v ], kp) in
        x :: pairs rest
      | _ -> []
    in
    App (prelude "Map.of" p, [ list_of p (pairs items) ], p)
  | ERecord (c, cp, fields, p) -> Sugar ("record", (Var (apply_alias al c, cp), false) :: lower_fields lo fields, p)
  | ECopy (c, cp, v, fields, p) ->
    let v = lo v in
    Sugar ("copy", (Var (apply_alias al c, cp), false) :: (v, false) :: lower_fields lo fields, p)
  | ERe (x, xp, p) ->
    (match !regex_error x with
     | Some m -> err xp "E0323" ("invalid regular expression (InvalidRegex): " ^ m)
     | None -> ());
    App (prelude "#Regex.checked" p, [ Str (x, xp) ], p)
  | EAt (x, ty, p) -> let x = lo x in At (x, lower_ty al [] ty, p)
  | ERange (a, b, incl, p) ->
    let a = lo a in
    let b = lo b in
    App (prelude (if incl then "List.range" else "List.range-until") p, [ a; b ], p)
  | EResume (v, p) ->
    if not arm then err p "E0380" "`resume` can only be used in an arm of `handle` for an operation";
    App (Var ("#resume", p), [ lo v ], p)
  | EHandle (c, arms, p) ->
    let seen = ref SS.empty in
    let harms =
      List.map
        (fun a ->
          let is_pure = a.op = "pure" in
          let op = if is_pure then "pure" else apply_alias al a.op in
          if SS.mem op !seen then err a.hpos "E0381" (sf "`%s` has two arms in the same `handle`" a.op);
          seen := SS.add op !seen;
          let params =
            List.map (function PVar (n, np) -> QName (n, np) | PWild wp -> QWild wp | q -> QPat q) a.hpats
          in
          if is_pure && List.length params <> 1 then
            err a.hpos "E0382" "the `pure` arm of `handle` takes exactly one pattern (`| pure x -> body`)";
          if (not is_pure) && count_resume a.hbody >= 2 then
            warn ds a.hpos "W0015"
              "`resume` is used twice in this arm (a resumption can be used once; the second use is a runtime error)";
          let params = if is_pure then params else params @ [ QName ("#resume", a.op_pos) ] in
          { fop = op; fop_pos = a.op_pos; ffn = lower_lambda ds ~arm:(not is_pure) al params a.hbody a.hpos })
        arms
    in
    let c = lo c in
    Handle (c, harms, p)
  | EExtern (_, _, p) ->
    err p "E0346"
      "`extern` can only be the whole right side of a binding directly inside a namespace (with a type annotation)"

and lower_fields lo fields =
  List.map (fun (f, fp, x) -> let x = lo x in (App (Var (f, fp), [ x ], fp), true)) fields

and lower_lambda ds ~arm al params body p =
  let parts =
    List.mapi
      (fun i q ->
        let k = i + 1 in
        match q with
        | QName (n, np) -> (Var ("_", np), fun acc -> Bind (n, pct k np, acc, np))
        | QWild wp -> (Var ("_", wp), Fun.id)
        | QTyped (n, np, ty) ->
          (lower_ty al [] ty, if n = "_" then Fun.id else fun acc -> Bind (n, pct k np, acc, np))
        | QPat pat ->
          let pp = Syntax.pat_pos pat in
          (Var ("_", pp), fun acc -> Destr (lower_pat al pat, pct k pp, acc, pp)))
      params
  in
  let seen = ref SS.empty in
  List.iter
    (fun q ->
      let names =
        match q with
        | QName (n, np) | QTyped (n, np, _) -> if n = "_" then [] else [ (n, np) ]
        | QPat pat -> pat_vars pat
        | QWild _ -> []
      in
      List.iter
        (fun (n, np) ->
          if SS.mem n !seen then err np "E0347" (sf "the parameter `%s` appears twice" n);
          seen := SS.add n !seen)
        names)
    params;
  let b = List.fold_right (fun (_, f) acc -> f acc) parts (lower ds ~arm al body) in
  Lam (List.map fst parts, b, p)

(* { }: an unordered group of bindings and the last expression *)
and lower_block ds ~arm al0 items last p =
  let al = aliases_of ds items @ al0 in
  let lo x = lower ds ~arm al x in
  let anns : (string, pos * e) Hashtbl.t = Hashtbl.create 8 in
  let ann_order = ref [] in
  let defs = ref [] in
  let seen = ref SS.empty in
  let define n np rhs =
    if SS.mem n !seen then
      err np "E0348" (sf "`%s` is bound twice in the same `{ }` (make an inner `{ }` to hide a name)" n);
    seen := SS.add n !seen;
    defs := (n, np, rhs) :: !defs
  in
  let no_types p = err p "E0354" "type definitions can only be written directly inside a namespace (not inside `{ }`)" in
  List.iter
    (function
      | IValue (n, np, x, dep) ->
        (match dep with
         | Some (_, dp) -> err dp "E0349" "`deprecated` can only follow bindings directly inside a namespace"
         | None -> ());
        let x = lo x in
        define n np x
      | IAnn (n, np, ty, cons, _) ->
        if Hashtbl.mem anns n then err np "E0350" (sf "`%s` has two type annotations" n);
        if has_hole ty then
          err np "E0351"
            "names with per-type implementations (annotations with holes) can only be declared directly inside a namespace";
        (match cons with
         | w :: _ ->
           err w.wvpos "E0352" "`where` constraints can only be written on annotations directly inside a namespace"
         | [] -> ());
        ann_order := n :: !ann_order;
        Hashtbl.replace anns n (np, lower_ty al [] ty)
      | IDestr (pat, x, dp) ->
        let tmp = fresh ds "d" in
        let x = lo x in
        define tmp dp x;
        let core = lower_pat al pat in
        List.iter (fun (v, vp) -> define v vp (Destr (core, Var (tmp, dp), Var (v, vp), dp))) (pat_vars pat)
      | IExpr x ->
        let xp = expr_pos x in
        warn ds xp "W0013" "this item has no name and is not evaluated (to run steps in order, use `do { }`)";
        let u = fresh ds "u" in
        let x = lo x in
        define u xp x
      | INsAlias _ -> ()
      | IImpl (_, ip, _, _) ->
        err ip "E0353" "per-type implementations can only be written directly inside a namespace"
      | IType d -> no_types d.tpos
      | IEffect d ->
        err d.epos "E0383" "effect declarations can only be written directly inside a namespace (not inside `{ }`)"
      | IAlias (_, ap, _, _, _) -> no_types ap
      | INs (_, np, _) ->
        err np "E0355"
          "a namespace can only be bound directly inside a file or a namespace (not inside `{ }` or `do { }`)"
      | IProject (_, pp) -> err pp "E0356" "`project { }` can only be written directly inside a file")
    items;
  List.iter
    (fun n ->
      if not (SS.mem n !seen) then
        err (fst (Hashtbl.find anns n)) "E0357" (sf "the type annotation of `%s` has no definition" n))
    (List.rev !ann_order);
  let entries = List.rev_map (fun (n, np, rhs) -> (n, np, Option.map snd (Hashtbl.find_opt anns n), rhs)) !defs in
  let body = lo last in
  if entries = [] then body else LetRec (entries, body, p)

(* do: `x <- e, rest` is `then (\x. rest) e` *)
and lower_do ds ~arm al stmts p =
  let lo x = lower ds ~arm al x in
  let anns : (string * e) list ref = ref [] in
  let take x =
    match List.assoc_opt x !anns with
    | Some t -> anns := List.remove_assoc x !anns; Some t
    | None -> None
  in
  let annotate x xp e = match take x with Some ty -> App (Lam ([ ty ], pct 1 xp, xp), [ e ], xp) | None -> e in
  let rec go = function
    | [] -> err p "E0358" "`do { }` is empty"
    | [ SExpr e ] ->
      (match !anns with
       | (x, _) :: _ -> err p "E0357" (sf "the type annotation of `%s` has no definition" x)
       | [] -> ());
      lo e
    | [ s ] ->
      let sp =
        match s with
        | SBind (_, sp, _) | SLet (_, sp, _) | SDestr (_, _, sp) | SAnn (_, sp, _) -> sp
        | SExpr e -> expr_pos e
      in
      err sp "E0359" "the last item of `do { }` must be an expression, not a binding"
    | SAnn (x, xp, ty) :: rest ->
      if List.mem_assoc x !anns then err xp "E0350" (sf "`%s` has two type annotations" x);
      anns := (x, lower_ty al [] ty) :: !anns;
      go rest
    | SBind (x, xp, e) :: rest ->
      let ty = match take x with Some t -> t | None -> Var ("_", xp) in
      let r = go rest in
      let k = Lam ([ ty ], (if x = "_" then r else Bind (x, pct 1 xp, r, xp)), xp) in
      let e = lo e in
      App (prelude "then" xp, [ k; App (Var ("#dobind", xp), [ e ], xp) ], xp)
    | SLet (x, xp, e) :: rest ->
      let tmp = fresh ds "t" in
      let ex = annotate x xp (lo e) in
      let r = go rest in
      Bind (tmp, ex, Bind (x, Var (tmp, xp), r, xp), xp)
    | SDestr (pat, e, dp) :: rest ->
      let tmp = fresh ds "t" in
      let e = lo e in
      let r = go rest in
      Bind (tmp, e, Destr (lower_pat al pat, Var (tmp, dp), r, dp), dp)
    | SExpr e :: rest ->
      let ep = expr_pos e in
      let r = go rest in
      let e = lo e in
      App (prelude "then" ep, [ Lam ([ Var ("_", ep) ], r, ep); e ], ep)
  in
  go stmts

(* ---- type definitions ---- *)
let rec same_ast a b =
  match (a, b) with
  | Var (x, _), Var (y, _) -> x = y
  | App (f, xs, _), App (g, ys, _) -> same_ast f g && List.compare_lengths xs ys = 0 && List.for_all2 same_ast xs ys
  | _ -> false

(* derived implementations (`derive` lines): name, right side *)
let derive_impls ds (info : sum_info) self_ty name np p : (string * e) list =
  let v n = prelude n p in
  let str x = Str (x, p) in
  let app f args = App (f, args, p) in
  let concat a b = app (v "#Text.concat") [ a; b ] in
  let rec has_fn = function
    | Var ("->", _) -> true | App (f, args, _) -> has_fn f || List.exists has_fn args | _ -> false
  in
  let ctors = info.ctors in
  let short = last_segment in
  let range a b = List.init (max 0 (b - a + 1)) (fun i -> a + i) in
  if List.exists (fun (_, fs, _) -> List.exists has_fn fs) ctors then
    err np "E0342" (sf "the type `%s` has a field of function type, so `%s` cannot be derived for it" info.full name);
  let two_arms per_pair =
    let arm i (_, fs, _) =
      let n = List.length fs in
      let xf j = Var (sf "#x%d" j, p) in
      let y_arms =
        List.mapi
          (fun j (_, gs, _) ->
            let k = List.length gs in
            per_pair i j k (List.map (fun q -> (xf q, pct q p)) (range 1 k)))
          ctors
      in
      let compare_y = app (Var ("#y", p)) y_arms in
      if n = 0 then compare_y
      else
        Lam (holes n p, List.fold_right (fun j acc -> Bind (sf "#x%d" j, pct j p, acc, p)) (range 1 n) compare_y, p)
    in
    Lam
      ( [ self_ty; self_ty ],
        Bind ("#xv", pct 1 p, Bind ("#y", pct 2 p, app (Var ("#xv", p)) (List.mapi arm ctors), p), p), p )
  in
  let const k c = if k = 0 then c else Lam (holes k p, c, p) in
  match name with
  | "inspect" ->
    let field j = app (v "#inspect-field") [ app (v "inspect") [ pct (j + 1) p ] ] in
    let arm (c0, fs, names) =
      let n = List.length fs in
      (* the prelude's constructors by their short names, except those of a type in a prelude namespace *)
      let c = if info.path = None && not (String.contains c0 '.') then short c0 else c0 in
      if n = 0 then str c
      else
        match names with
        | Some ns when info.path <> None ->
          let parts =
            List.mapi
              (fun j f -> concat (str (" (" ^ f ^ " ")) (concat (app (v "inspect") [ pct (j + 1) p ]) (str ")")))
              ns
          in
          Lam (holes n p, concat (List.fold_left concat (str ("#record(" ^ c)) parts) (str ")"), p)
        | _ ->
          Lam
            ( holes n p,
              List.fold_left (fun acc j -> concat acc (concat (str " ") (field j))) (str c) (range 0 (n - 1)), p )
    in
    [ ("inspect", Lam ([ self_ty ], app (pct 1 p) (List.map arm ctors), p)) ]
  | "=" ->
    let d =
      two_arms (fun i j k fields ->
          if j <> i then const k (v "False")
          else if k = 0 then v "True"
          else begin
            let rec conj = function
              | [ e ] -> e | e :: rest -> app (v "and") [ e; conj rest ] | [] -> v "True"
            in
            Lam (holes k p, conj (List.map (fun (x, y) -> app (v "=") [ x; y ]) fields), p)
          end)
    in
    [ ("=", d) ]
  | "<" ->
    let gen fname lt gt eq chain =
      two_arms (fun i j k fields ->
          if j < i then const k gt
          else if j > i then const k lt
          else if k = 0 then eq
          else
            Lam
              ( holes k p,
                List.fold_right (fun (x, y) acc -> app (v chain) [ app (v fname) [ x; y ]; acc ]) fields eq, p ))
    in
    let some x = app (v "Some") [ x ] in
    let cdef = gen "compare" (v "Lt") (v "Gt") (v "Eq") "#c-then" in
    ds.derived_compare <- cdef :: ds.derived_compare;
    [ ("partial-compare", gen "partial-compare" (some (v "Lt")) (some (v "Gt")) (some (v "Eq")) "#pc-then");
      ("compare", cdef) ]
  | "display" -> [ ("display", Lam ([ self_ty ], app (v "inspect") [ pct 1 p ], p)) ]
  | "json" ->
    (* Named fields are an object, positional ones an array; a type whose constructors have no fields is a string;
       with two or more constructors, one with fields is {"C": payload} *)
    let list xs = List.fold_right (fun x acc -> app (v "Cons") [ x; acc ]) xs (v "Nil") in
    let pair a b = app (v "Pair") [ a; b ] in
    let lam1 n body = Lam ([ Var ("_", p) ], Bind (n, pct 1 p, body, p), p) in
    let jthen r n k = app (v "#json-then") [ r; lam1 n k ] in
    let ok x = app (v "Ok") [ x ] in
    let num k = Num (NNum (Value.Int k), p) in
    let ctor_ref c0 = ref_name info.path (short c0) p in
    let single = List.length ctors = 1 in
    let enum_only = List.for_all (fun (_, fs, _) -> fs = []) ctors in
    let field_var j = Var (sf "#f%d" j, p) in
    let to_json j = app (v "to-json") [ field_var j ] in
    let payload_to n = function
      | Some ns -> app (v "#json-obj") [ list (List.mapi (fun j f -> pair (str f) (to_json j)) ns) ]
      | None -> app (v "#json-arr") [ list (List.init n to_json) ]
    in
    let to_arm (c0, fs, names) =
      let n = List.length fs in
      if n = 0 then app (v "#json-str") [ str (short c0) ]
      else begin
        let body =
          if single then payload_to n names
          else app (v "#json-obj") [ list [ pair (str (short c0)) (payload_to n names) ] ]
        in
        Lam
          ( holes n p,
            List.fold_right (fun j acc -> Bind (sf "#f%d" j, pct (j + 1) p, acc, p)) (range 0 (n - 1)) body, p )
      end
    in
    let to_def = Lam ([ self_ty ], app (pct 1 p) (List.map to_arm ctors), p) in
    let g j = sf "#g%d" j in
    let build c0 n = if n = 0 then ctor_ref c0 else app (ctor_ref c0) (List.init n (fun j -> Var (g j, p))) in
    let decode_fields src c0 n = function
      | Some ns ->
        let l = List.mapi (fun j f -> (j, f)) ns in
        jthen (app (v "#json-object") [ src ]) "#m"
          (List.fold_right
             (fun (j, f) acc -> jthen (app (v "#json-key") [ str f; Var ("#m", p) ]) (g j) acc)
             l (ok (build c0 n)))
      | None ->
        jthen (app (v "#json-array") [ num n; src ]) "#l"
          (List.fold_right
             (fun j acc -> jthen (app (v "#json-item") [ num j; Var ("#l", p) ]) (g j) acc)
             (range 0 (n - 1)) (ok (build c0 n)))
    in
    let names = list (List.map (fun (c, _, _) -> str (short c)) ctors) in
    let eq_s x c0 = app (v "=") [ x; str (short c0) ] in
    let iff c a b = app (v "#json-if") [ c; a; b ] in
    let of_body =
      if enum_only then begin
        let s = Var ("#s", p) in
        jthen (app (v "#json-string") [ Var ("#j", p) ]) "#s"
          (List.fold_right
             (fun (c, _, _) acc -> iff (eq_s s c) (ok (ctor_ref c)) acc)
             ctors
             (app (v "#json-unknown") [ s; names ]))
      end
      else if single then begin
        let c0, fs, ns = List.hd ctors in
        decode_fields (Var ("#j", p)) c0 (List.length fs) ns
      end
      else begin
        let vv = Var ("#v", p) in
        let tag = app (v "Pair.first") [ vv ] in
        jthen (app (v "#json-variant") [ Var ("#j", p) ]) "#v"
          (List.fold_right
             (fun (c0, fs, ns) acc ->
               let arm =
                 if fs = [] then app (v "#json-none") [ vv; ok (ctor_ref c0) ]
                 else
                   app (v "#json-at")
                     [ str (short c0);
                       jthen (app (v "#json-payload") [ vv ]) "#p" (decode_fields (Var ("#p", p)) c0 (List.length fs) ns) ]
               in
               iff (eq_s tag c0) arm acc)
             ctors
             (app (v "#json-unknown") [ tag; names ]))
      end
    in
    [ ("to-json", to_def); ("of-json", lam1 "#j" of_body) ]
  | other ->
    err np "E0343" (sf "`derive` can only create `=`, `inspect`, `display`, `<` and `json` (not `%s`)" other)

(* number k when n is "%k" *)
let pct_index n =
  let l = String.length n in
  if l > 1 && l < 8 && n.[0] = '%' && Lexer.string_forall Numlit.is_dec (String.sub n 1 (l - 1)) then
    Some (int_of_string (String.sub n 1 (l - 1)))
  else None

let distinct l =
  let seen = ref SS.empty in
  List.filter (fun x -> if SS.mem x !seen then false else (seen := SS.add x !seen; true)) l

type lctor = { c : string; cp : pos; fs : e list; names : string list option; st : bool list }

(* a type definition: the items for the namespace and the accessor items for the namespace of the type's name *)
let expand_type ds al path (d : tdef) : xitem list * xitem list =
  let p = d.tpos in
  let params = List.map fst d.params in
  let once code msg l =
    ignore
      (List.fold_left
         (fun seen (n, q) ->
           if SS.mem n seen then err q code (msg n);
           SS.add n seen)
         SS.empty l)
  in
  once "E0340" (sf "duplicate constructor name `%s`") (List.map (fun (c : cdef) -> (c.cn, c.cpos)) d.ctors);
  once "E0360" (sf "the type parameter `%s` appears twice") d.params;
  let ctors =
    List.map
      (fun (c : cdef) ->
        let is_named = function FNamed _ -> true | _ -> false in
        let named = List.for_all is_named c.cfields and any_named = List.exists is_named c.cfields in
        if any_named && not named then
          err c.cpos "E0335" (sf "named and unnamed fields cannot be mixed in the constructor `%s`" c.cn);
        let fs = List.map (function FPos t | FNamed (_, _, t) -> lower_ty al params t) c.cfields in
        let names =
          if any_named then begin
            let l = List.map (function FNamed (f, fp, _) -> (f, fp) | FPos t -> ("", ty_pos t)) c.cfields in
            once "E0334" (sf "duplicate field name `%s`") l;
            Some (List.map fst l)
          end
          else None
        in
        { c = c.cn; cp = c.cpos; fs; names; st = c.cstrict })
      d.ctors
  in
  let nparams = List.length params in
  let key = full_name path d.tname in
  let info =
    { full = key; path; nparams; ctors = List.map (fun c -> (full_name path c.c, c.fs, c.names)) ctors;
      strict = List.map (fun c -> c.st) ctors }
  in
  Hashtbl.replace ds.sum_table key info;
  (* 1. the core type *)
  let fields_of c = if c.fs = [] then Var ("Fields", c.cp) else App (Var ("Fields", c.cp), c.fs, c.cp) in
  let sum = App (Var ("Sum", p), List.map fields_of ctors, p) in
  let rhs = if nparams = 0 then sum else Lam (List.map (fun (_, vp) -> Var ("Type", vp)) d.params, sum, p) in
  (* 2. constructors: annotation and definition. %k becomes a type variable *)
  let rec subst e =
    match e with
    | Var (n, vp) -> ( match pct_index n with Some k when k >= 1 && k <= nparams -> Var (tvar k, vp) | _ -> e)
    | App (f, args, ap) -> App (subst f, List.map subst args, ap)
    | e -> e
  in
  let self_ty cp =
    let t = ref_name path d.tname cp in
    if nparams = 0 then t else App (t, List.init nparams (fun k -> Var (tvar (k + 1), cp)), cp)
  in
  let m = List.length ctors in
  let ctor_items =
    List.concat
      (List.mapi
         (fun i { c; cp; fs; st; _ } ->
           let n = List.length fs in
           let ann = List.fold_right (fun f acc -> App (Var ("->", cp), [ subst f; acc ], cp)) fs (self_ty cp) in
           let fname j = sf "#f%d" j in
           let arm = pct (i + 1) cp in
           let vars = List.init n (fun j -> Var (fname (j + 1), cp)) in
           let arms0 = Lam (holes m cp, (if n = 0 then arm else App (arm, vars, cp)), cp) in
           let arms =
             List.fold_right
               (fun (j, b) acc -> if b then App (Var ("#strict", cp), [ Var (fname (j + 1), cp); acc ], cp) else acc)
               (List.mapi (fun j b -> (j, b)) st)
               arms0
           in
           let df =
             if n = 0 then arms
             else
               Lam
                 ( holes n cp,
                   List.fold_right (fun j acc -> Bind (fname j, pct j cp, acc, cp)) (List.init n (fun j -> j + 1)) arms,
                   cp )
           in
           ds.generated <- df :: ds.generated;
           [ XAnn (c, ann, cp, []); XDef (c, df, cp) ])
         ctors)
  in
  (* 3. accessors: only for fields every constructor has with the same type *)
  let all_named =
    List.filter_map (fun c -> Option.map (fun ns -> List.combine ns c.fs) c.names) ctors
  in
  let field_names = distinct (List.concat_map (fun c -> Option.value c.names ~default:[]) ctors) in
  let common f =
    List.length all_named = m
    &&
    match List.assoc_opt f (List.hd all_named) with
    | Some t0 ->
      List.for_all (fun fl -> match List.assoc_opt f fl with Some t -> same_ast t t0 | None -> false) all_named
    | None -> false
  in
  List.iter
    (fun f ->
      if not (common f) then ds.uncommon_fields <- SS.add (full_name path (d.tname ^ "." ^ f)) ds.uncommon_fields)
    field_names;
  let accessor f =
    let t0 = List.assoc f (List.hd all_named) in
    let ann = App (Var ("->", p), [ self_ty p; subst t0 ], p) in
    let arms =
      List.map
        (fun { c; cp; names; _ } ->
          let full = match path with None -> "prelude." ^ c | Some ps -> "root." ^ dotted (ps @ [ c ]) in
          let args = List.map (fun nm -> FAPat (if nm = f then FVar ("#x", cp) else FWild cp)) (Option.get names) in
          { fpats = [ FCon ("#" ^ full, cp, args) ]; fguard = None; fbody = Var ("#x", cp); fpos = cp })
        ctors
    in
    let df = Lam ([ Var ("_", p) ], Case (pct 1 p, arms, p), p) in
    ds.generated <- df :: ds.generated;
    [ XAnn (f, ann, p, []); XDef (f, df, p) ]
  in
  let accessors = List.concat_map accessor (List.filter common field_names) in
  (* 4. derived implementations *)
  let impls =
    List.concat_map
      (fun (n, np) ->
        List.map (fun (name, df) -> XImpl (name, self_ty p, df, np, Some info)) (derive_impls ds info (self_ty p) n np p))
      d.derive
  in
  let dep = match d.tdep with Some (desc, dp) -> [ XDeprecated (d.tname, dp, desc) ] | None -> [] in
  ((XType (d.tname, rhs, p) :: ctor_items) @ impls @ dep, accessors)

(* ---- namespaces ---- *)
let add_ns ds n = ds.user_namespaces <- SS.add n ds.user_namespaces

let rec collect_namespaces ds path items =
  List.iter
    (function
      | INs (n, _, sub) -> add_ns ds (dotted (path @ [ n ])); collect_namespaces ds (path @ [ n ]) sub
      | IType d -> add_ns ds (dotted (path @ [ d.tname ]))
      | IEffect d -> add_ns ds (dotted (path @ [ d.ename ]))
      | _ -> ())
    items

(* items of a namespace (or of the prelude when path = None) *)
let rec lower_items ds al0 path items : xitem list =
  let al = aliases_of ds items @ al0 in
  let lo x = lower ds ~arm:false al x in
  let path_l = Option.value path ~default:[] in
  let anns = Hashtbl.create 16 in
  List.iter (function IAnn (n, _, ty, _, _) -> Hashtbl.replace anns n ty | _ -> ()) items;
  let type_ns : (string * (pos * xitem list)) list ref = ref [] in (* reversed *)
  let set_type_ns n x = type_ns := (n, x) :: List.remove_assoc n !type_ns in
  let out = ref [] in
  let emit x = out := x :: !out in
  let deprecated n = function Some (desc, dp) -> emit (XDeprecated (n, dp, desc)) | None -> () in
  List.iter
    (function
      | IType d ->
        let own, accs = expand_type ds al path d in
        List.iter emit own;
        set_type_ns d.tname (d.tpos, accs)
      | IEffect d ->
        if List.mem_assoc d.ename !type_ns then
          err d.epos "E0384" (sf "`%s` is defined twice in the same place" d.ename);
        emit (XEffect (d.ename, List.length d.eparams, d.epos));
        let p = d.epos in
        let label =
          if d.eparams = [] then Var (d.ename, p)
          else App (Var (d.ename, p), List.map (fun (v, vp) -> Var (v, vp)) d.eparams, p)
        in
        let seen = ref SS.empty in
        let ops =
          List.concat_map
            (fun (op, op_pos, ty) ->
              if SS.mem op !seen then err op_pos "E0385" (sf "the operation `%s` is declared twice" op);
              seen := SS.add op !seen;
              let rec split = function
                | TArrow (a, b, _) -> let args, r = split b in (a :: args, r)
                | t -> ([], t)
              in
              let args, res = split ty in
              let row = App (Var ("#row", op_pos), [ label; Var ("r#", op_pos) ], op_pos) in
              let eff = App (Var ("Eff", op_pos), [ row; lower_ty al [] res ], op_pos) in
              let full =
                List.fold_right (fun a acc -> App (Var ("->", op_pos), [ lower_ty al [] a; acc ], op_pos)) args eff
              in
              let key = dotted (path_l @ [ d.ename; op ]) in
              Hashtbl.replace ds.op_keys key (List.length args);
              let ekey = dotted (path_l @ [ d.ename ]) in
              Hashtbl.replace ds.effect_ops ekey
                (key :: Option.value (Hashtbl.find_opt ds.effect_ops ekey) ~default:[]);
              [ XAnn (op, full, op_pos, []);
                XDef (op, Var (sf "#perform:%d:%s" (List.length args) key, op_pos), op_pos) ])
            d.ops
        in
        set_type_ns d.ename (d.epos, ops)
      | _ -> ())
    items;
  let ns_seen = ref SS.empty in
  List.iter
    (function
      | IType _ | INsAlias _ | IEffect _ -> ()
      | IAlias (n, p, params, ty, dep) ->
        let body = lower_ty al (List.map fst params) ty in
        emit
          (XType (n, (if params = [] then body else Lam (List.map (fun (_, vp) -> Var ("Type", vp)) params, body, p)), p));
        deprecated n dep
      | IValue (n, p, EExtern (file, fn, ep), dep) ->
        let ety =
          match Hashtbl.find_opt anns n with
          | Some t -> lower_ty al [] t
          | None -> err ep "E0361" (sf "`%s`: an `extern` binding needs a type annotation `%s: Type`" n n)
        in
        let k = List.length ds.externs in
        ds.externs <- { ety; efile = file; efn = fn; efull = dotted (path_l @ [ n ]); epos = ep } :: ds.externs;
        emit (XDef (n, Var (sf "#extern:%d" k, ep), p));
        deprecated n dep
      | IValue (n, p, e, dep) ->
        let e = lo e in
        emit (XDef (n, e, p));
        deprecated n dep
      | IAnn (n, p, ty, cons, dep) ->
        if has_hole ty then begin
          (match cons with
           | w :: _ -> err w.wvpos "E0362" "a declaration with holes cannot have `where` constraints"
           | [] -> ());
          emit (XDecl (n, lower_ty al [] ty, p))
        end
        else emit (XAnn (n, lower_ty al [] ty, p, cons));
        deprecated n dep
      | IImpl (n, p, ty, e) ->
        let ty = lower_ty al [] ty in
        let e = lo e in
        emit (XImpl ((if String.contains n '.' then apply_alias al n else n), ty, e, p, None))
      | IDestr (pat, e, dp) ->
        let tmp = fresh ds "d" in
        let e = lo e in
        emit (XDef (tmp, e, dp));
        let core = lower_pat al pat in
        List.iter (fun (v, vp) -> emit (XDef (v, Destr (core, Var (tmp, dp), Var (v, vp), dp), vp))) (pat_vars pat)
      | INs (n, p, sub) ->
        if SS.mem n !ns_seen then err p "E0363" (sf "there are two namespaces named `%s` in the same place" n);
        ns_seen := SS.add n !ns_seen;
        let sub_path = path_l @ [ n ] in
        let inner = lower_items ds al (Some sub_path) sub in
        let accs = match List.assoc_opt n !type_ns with Some (_, a) -> a | None -> [] in
        type_ns := List.remove_assoc n !type_ns;
        List.iter
          (function
            | XAnn (a, _, _, _) ->
              List.iter
                (function
                  | (XDef (b, _, bp) | XDecl (b, _, bp) | XAnn (b, _, bp, _)) when a = b ->
                    Diag.type_err bp "E0364"
                      (sf "`%s` clashes with the accessor `%s.%s` made from the type definition" b n a)
                  | _ -> ())
                inner
            | _ -> ())
          accs;
        emit (XSub { nsname = n; nspath = sub_path; nspos = p; items = accs @ inner })
      | IExpr e -> err (expr_pos e) "E0290" "expected a binding `name: value` (an expression cannot stand alone here)"
      | IProject (_, pp) -> err pp "E0356" "`project { }` can only be written directly inside a file")
    items;
  List.iter
    (fun (n, (p, accs)) ->
      if accs <> [] then emit (XSub { nsname = n; nspath = path_l @ [ n ]; nspos = p; items = accs }))
    (List.rev !type_ns);
  List.rev !out

(* the prelude: a flat list of items (namespaces become dotted names) *)
let lower_prelude ds items =
  let rec flatten prefix x =
    match x with
    | XSub ns -> List.concat_map (flatten (prefix ^ ns.nsname ^ ".")) ns.items
    | XAnn (n, t, p, c) -> [ XAnn (prefix ^ n, t, p, c) ]
    | XDef (n, e, p) -> [ XDef (prefix ^ n, e, p) ]
    | XDecl (n, t, p) -> [ XDecl (prefix ^ n, t, p) ]
    | XImpl (n, t, e, p, d) -> [ XImpl (prefix ^ n, t, e, p, d) ]
    | x -> [ x ]
  in
  (* a type in a namespace of the prelude (Json: { type Json: ... }) is lowered as a type of the prelude named with
     the namespace, as are its constructors, before the namespace *)
  let lift ns (d : tdef) =
    let own = d.tname in
    let rec ty = function
      | TName (n, p) when n = own -> TName (ns ^ "." ^ n, p)
      | TApp (h, as_, p) -> TApp (ty h, List.map ty as_, p)
      | TArrow (a, b, p) -> TArrow (ty a, ty b, p)
      | x -> x
    in
    { d with
      tname = ns ^ "." ^ own;
      ctors =
        List.map
          (fun (c : cdef) ->
            { c with
              cn = ns ^ "." ^ c.cn;
              cfields = List.map (function FPos t -> FPos (ty t) | FNamed (n, p, t) -> FNamed (n, p, ty t)) c.cfields })
          d.ctors }
  in
  let is_type = function IType _ -> true | _ -> false in
  let lifted =
    List.concat_map
      (function
        | INs (n, p, sub) when List.exists is_type sub ->
          let types, rest = List.partition is_type sub in
          List.map (function IType d -> IType (lift n d) | x -> x) types @ if rest = [] then [] else [ INs (n, p, rest) ]
        | x -> [ x ])
      items
  in
  (* keep the written order: each type definition is lowered where it stands *)
  let chunks = ref [] and cur = ref [] in
  let flush () = if !cur <> [] then (chunks := List.rev !cur :: !chunks; cur := []) in
  List.iter
    (function (IType _ | IEffect _) as t -> flush (); chunks := [ t ] :: !chunks | x -> cur := x :: !cur)
    lifted;
  flush ();
  List.concat_map (fun c -> List.concat_map (flatten "") (lower_items ds [] None c)) (List.rev !chunks)

(* user sources: namespaces *)
let lower_program ds nss : xns list =
  List.iter (fun (n, _, items) -> add_ns ds n; collect_namespaces ds [ n ] items) nss;
  List.map
    (fun (n, p, items) -> { nsname = n; nspath = [ n ]; nspos = p; items = lower_items ds [] (Some [ n ]) items })
    nss
