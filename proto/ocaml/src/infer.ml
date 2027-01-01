(* Inference of expressions. Each expression gives its type and its code in the core language. *)
open Types
open Base

let prelude_decl c name = match SMap.find_opt name c.tenv with Some (D d) -> Some d | _ -> None

let is_prelude_decl c name d = match prelude_decl c name with Some x -> x == d | None -> false

let is_op n = n <> "" && n <> "|>" && Lexer.string_forall (fun ch -> String.contains "+-*/=<>!&|^%~" ch) n

(* pass arguments one by one as long as the head's type is known. true if all were passed *)
let rec try_app c app =
  match app.args with
  | [] ->
    unify_at app.result app.head app.apos "the result type of the function application does not match";
    true
  | (ta, p) :: rest -> (
    let step pt r =
      flow_at pt ta p "the argument type does not match";
      app.head <- r;
      app.args <- rest;
      try_app c app
    in
    match prune app.head with
    | TVar _ -> false
    | TFun (pt, r, _) -> step pt r
    | TCon (d, targs, _) when d.is_sum && app.internal -> (
      app.on_match ();
      app.on_match <- ignore;
      match unfold d targs app.alevel with TFun (pt, r, _) -> step pt r | _ -> Diag.internal "unfold")
    | t -> (
      let taken = app.nargs - List.length app.args in
      if app.fname <> "" && taken > 0 then
        err p "E0547"
          (sf "`%s` takes %d argument%s, but %d are given (its value with %d is `%s`, not a function)" app.fname taken
             (if taken = 1 then "" else "s")
             app.nargs taken (show t));
      match List.assoc_opt p.off app.arg_vars with
      | Some op when is_op op ->
        err p "E0550" (sf "`%s` is written before its arguments: `%s a b`, not `a %s b`" op op op)
      | _ -> (
        let get =
          match t with
          | TCon (({ dns = None; dname = ("List" | "Array") as n; _ } : decl), _, _) -> Some (n ^ ".get i x")
          | TCon ({ dns = None; dname = "Map"; _ }, _, _) -> Some "Map.get key m"
          | _ -> None
        in
        match get with
        | Some g ->
          err p "E0551" (sf "a value of type `%s` is not a function (to get an element, write `%s`)" (show t) g)
        | None -> err p "E0420" (sf "applying arguments to a value that is not a function (type `%s`)" (show t)))))

(* ---- names referenced in an expression (not bound inside it) ---- *)
let rec free_names bound (e : E.e) acc0 =
  match e with
  | Var (n, _) ->
    if List.mem n bound || n = "_" || n = "#coerce" || pct_index n <> None || has_prefix prelude_prefix n
       || has_prefix "#extern:" n
    then acc0
    else n :: acc0
  | App (f, args, _) -> List.fold_left (fun acc a -> free_names bound a acc) (free_names bound f acc0) args
  | Lam (_, body, _) | SLam (_, body, _) -> free_names bound body acc0
  | Bind (n, rhs, body, _) ->
    let b = n :: bound in
    free_names b body (free_names b rhs acc0)
  | LetRec (entries, body, _) ->
    let b = List.map (fun (n, _, _, _) -> n) entries @ bound in
    List.fold_left (fun acc (_, _, _, r) -> free_names b r acc) (free_names b body acc0) entries
  | At (x, _, _) -> free_names bound x acc0
  | Sugar (_, items, _) ->
    List.fold_left
      (fun acc -> function
        | E.App (_, args, _), true -> List.fold_left (fun acc a -> free_names bound a acc) acc args
        | x, _ -> free_names bound x acc)
      acc0 items
  | Case (v, arms, _) ->
    List.fold_left
      (fun acc (a : E.farm) ->
        let vs = List.concat_map E.pat_var_names a.fpats @ bound in
        let acc = match a.fguard with Some g -> free_names vs g acc | None -> acc in
        free_names vs a.fbody acc)
      (free_names bound v acc0) arms
  | Destr (pat, rhs, body, _) -> free_names (E.pat_var_names pat @ bound) body (free_names bound rhs acc0)
  | _ -> acc0

(* a binding may refer to itself only when its right side starts with `\`, a constructor application or a list literal *)
let self_ref_ok (rhs : E.e) =
  let ctor_name n =
    let l = last_part (shown_name n) in
    let up i = String.length l > i && l.[i] >= 'A' && l.[i] <= 'Z' in
    up 0 || (starts_us l && up 1)
  in
  match rhs with
  | Lam _ | SLam _ -> true
  | App (Var (n, _), _, _) when ctor_name n || n = prelude_prefix ^ "#List.concat" -> true
  | _ -> List.exists (has_prefix "#d") (free_names [] rhs [])

let self_ref_error p name =
  if name <> "" && name.[0] = '#' then
    err p "E0531"
      "the right side of this destructuring refers to the names it binds, directly or through other bindings (only a right side starting with `\\`, a constructor application or a list literal can refer to itself)"
  else
    err p "E0530"
      (sf
         "`%s` refers to itself, directly or through other bindings, but its right side does not start with `\\`, a constructor application or a list literal"
         name)

let check_self_refs c =
  List.iter (fun (p, name, rhs) -> if not (self_ref_ok rhs) then self_ref_error p name) (List.rev c.self_checks);
  c.self_checks <- []

(* Tarjan's strongly connected components of 0..n-1, dependencies first *)
let sccs n (succ : int -> int list) : int list list =
  let index = Array.make n (-1) and low = Array.make n 0 and on_stack = Array.make n false in
  let stack = ref [] and counter = ref 0 and out = ref [] in
  let rec visit v =
    index.(v) <- !counter;
    low.(v) <- !counter;
    incr counter;
    stack := v :: !stack;
    on_stack.(v) <- true;
    List.iter
      (fun w ->
        if index.(w) < 0 then begin visit w; low.(v) <- min low.(v) low.(w) end
        else if on_stack.(w) then low.(v) <- min low.(v) index.(w))
      (succ v);
    if low.(v) = index.(v) then begin
      let rec pop comp =
        match !stack with
        | w :: r -> stack := r; on_stack.(w) <- false; if w = v then w :: comp else pop (w :: comp)
        | [] -> comp
      in
      out := pop [] :: !out
    end
  in
  for v = 0 to n - 1 do if index.(v) < 0 then visit v done;
  List.rev !out

let num_lit c : Syntax.numv -> ty * Core.t = function
  | NNum q -> (tcon c.d.num [], Lit q)
  | NFloat f -> (tcon c.d.float [], Lit (Value.Float f))

let same_entry a b =
  match (a, b) with
  | E_def a, E_def b -> a == b
  | E_group a, E_group b -> a == b
  | E_ann a, E_ann b -> a == b
  | E_self a, E_self b -> a == b
  | E_tent a, E_tent b -> a == b
  | E_pending, E_pending -> true
  | _ -> false

let rec apps_loop c =
  let blocked = List.filter (fun a -> not (try_app c a)) c.pending_apps in
  c.pending_apps <- blocked;
  match blocked with
  | [] -> ()
  | a :: _ ->
    (match (prune a.head, a.args) with
     | (TVar _ as h), (_, p) :: _ ->
       unify_at h (tfun (fresh_var a.alevel) (fresh_var a.alevel)) p "not a function"
     | _ -> ());
    apps_loop c

(* the entry of a name for `@`: not a local binding *)
let group_entry c name p =
  if locally_bound c name then None
  else if has_prefix prelude_prefix name then prelude_value c (drop_prefix prelude_prefix name)
  else Option.map fst (resolve_value_full ~pos:p c name)

let conv_at_type c (ty : E.e) =
  (match ty with
   | (Var (n, p) | App (Var (n, p), _, _)) when not (is_type_name n) ->
     err p "E0424" (sf "`@` takes a type, not the type variable `%s`" n)
   | _ -> ());
  conv_type ~partial:true c (Some c.def_vm) ty

let holes_text n = String.concat " " (List.init n (fun i -> sf "@T%d" (i + 1)))

(* ---- inference ---- *)
let rec infer c (e : E.e) : ty * Core.t =
  match e with
  | Var (name, p) -> infer_var c name p
  | Num (v, _) -> num_lit c v
  | Str (s, _) -> (tcon c.d.text [], Lit (Value.Text s))
  | App (Var ("#dobind", _), [ x ], _) -> infer_dobind c x
  | App (Var ("#coerce", _), [ x0 ], p) ->
    let x, is_bind = match x0 with App (Var ("#dobind", _), [ y ], _) -> (y, true) | x -> (x, false) in
    let tx, cx = infer c x in
    let u = fresh_var c.level in
    let h = Core.new_hole () in
    c.coercions <- (tx, u, h, cx, p, List.length c.scope - 1, is_bind) :: c.coercions;
    (u, Hole h)
  | App (f, args, _) -> infer_app c e f args
  | Lam (types, body, _) ->
    let ps = List.map (conv_type c (Some c.def_vm)) types in
    let ids = List.map (fun _ -> fresh_id c) ps in
    push_frame c (F_lam (ps, ids));
    let tb, cb = infer c body in
    pop_frame c;
    (fun_chain ps tb, Lam (ids, cb))
  | SLam (n, body, _) ->
    let ps = List.init n (fun _ -> fresh_var c.level) in
    let ids = List.map (fun _ -> fresh_id c) ps in
    push_frame c (F_slam (ps, ids));
    let tb, cb = infer c body in
    pop_frame c;
    (fun_chain ps tb, Lam (ids, cb))
  | Bind (name, rhs, body, p) -> local_def c name rhs body p
  | LetRec (entries, body, _) -> infer_letrec c entries body
  | At (x, ty, p) -> infer_at c x ty p
  | Handle (x, arms, p) -> infer_handle c x arms p
  | Sugar _ | Case _ | Destr _ -> Diag.internal ("unexpanded sugar at " ^ Source.show_pos (E.pos e))

and infer_app c e f args =
  (match (f, args) with
   | Var ("^", _), [ _; Num (NNum q, qp) ] when (not (Num.is_int q)) && not (locally_bound c "^") -> (
     match (resolve_value c "^", prelude_value c "^") with
     | Some a, Some b when same_entry a b ->
       warn c qp "W0007"
         (sf
            "the exponent %s of `^` is not an integer (it is truncated to %s; use `Math.pow` for approximate powers)"
            (Num.show q) (Num.show (Num.trunc q)))
     | _ -> ())
   | _ -> ());
  let tf, cf = infer c f in
  let params = if c.has_info = [] then [] else fst (fun_params tf) in
  let targs =
    List.mapi
      (fun i a0 ->
        let a =
          match List.nth_opt params i with Some pt when has_inside c pt -> Expand.coerce_sites a0 | _ -> a0
        in
        let ta, ca = infer c a in
        ((ta, E.pos a), ca))
      args
  in
  let internal =
    match f with
    | Var (n, _) ->
      n <> "" && (n.[0] = '#' || n.[0] = '%') && not (has_prefix prelude_prefix n || has_prefix root_prefix n)
    | _ -> false
  in
  let fname = match f with Var (n, _) when not internal -> shown_name n | _ -> "" in
  let arg_codes = List.map snd targs in
  let p = E.pos e in
  let code = { Core.target = App (cf, arg_codes, p) } in
  let app =
    { head = tf; args = List.map fst targs; result = fresh_var c.level; alevel = c.level; apos = E.pos f; internal;
      fname; nargs = List.length args;
      arg_vars = List.filter_map (function E.Var (n, vp) -> Some (vp.off, n) | _ -> None) args;
      on_match = (if internal then fun () -> code.target <- Match (cf, arg_codes, p) else ignore) }
  in
  let list_literal =
    match (f, args, targs) with
    | Var (n, fp), [ x; _ ], [ ((tx, _), _); ((trest, _), _) ]
      when n = prelude_prefix ^ "Cons" && fp.off = (E.pos x).off -> Some (tx, trest)
    | _ -> None
  in
  let finished =
    try try_app c app
    with Diag.Error { code = "E0403"; pos = Some ep; _ } as ex when list_literal <> None ->
      let tx, trest = Option.get list_literal in
      let elem = match prune trest with TCon (_, [ e1 ], _) -> e1 | t -> t in
      (match (prune elem, prune tx) with
       | TFun _, TCon (d, _, _) when d.is_sum -> raise ex
       | TCon (d, _, _), TFun _ when d.is_sum -> raise ex
       | _ -> ());
      let se, sx = show2 elem tx in
      err ep "E0548"
        (sf
           "the elements of a list must have the same type: this element has the type `%s`, but the one before it has the type `%s`"
           se sx)
  in
  if not finished then c.pending_apps <- app :: c.pending_apps;
  (app.result, if internal then Hole code else code.target)

and infer_var c name p : ty * Core.t =
  check_pct name p;
  if has_prefix "#perform:" name then begin
    let rest = drop_prefix "#perform:" name in
    let i = String.index rest ':' in
    let k = int_of_string (String.sub rest 0 i) in
    let ps = List.init k (fun _ -> fresh_var c.level) in
    (fun_chain ps (fresh_var c.level), Perform (String.sub rest (i + 1) (String.length rest - i - 1), k))
  end
  else if name = "_" then err p "E0441" "`_` is a reserved symbol and cannot be used as a value"
  else if has_prefix prelude_prefix name then
    let n = drop_prefix prelude_prefix name in
    infer_entry c (prelude_value c n) n p
  else if has_prefix "#extern:" name then infer_extern c (int_of_string (drop_prefix "#extern:" name))
  else begin
    let slam_arg = if has_prefix "#s" name then pct_index ("%" ^ drop_prefix "#s" name) else None in
    match (slam_arg, pct_index name) with
    | Some k, _ -> (
      match List.find_map (function F_slam (ts, ids) -> Some (ts, ids) | _ -> None) c.scope with
      | Some (ts, ids) -> (List.nth ts (k - 1), Local (List.nth ids (k - 1), p))
      | None -> Diag.internal "reference to an inserted argument")
    | None, Some k -> (
      match List.find_map (function F_lam (ts, ids) -> Some (ts, ids) | _ -> None) c.scope with
      | Some (ts, ids) ->
        let n = List.length ts in
        if k < 1 || k > n then err p "E0442" (sf "there is no argument for `%s` (there are %d arguments)" name n);
        (List.nth ts (k - 1), Local (List.nth ids (k - 1), p))
      | None -> err p "E0443" (sf "`%s` cannot be used outside a lambda" name))
    | None, None -> (
      let local =
        if not (locally_bound c name) then None
        else
          List.find_map
            (function
              | F_bind b when b.bname = name -> Some b
              | F_group frs -> List.find_opt (fun b -> b.bname = name) frs
              | _ -> None)
            c.scope
      in
      match local with
      | Some b -> Record.reference c p name (To_local b.bpos) b.mono; (b.mono, Local (b.bid, p))
      | None -> (
        match resolve_value_full ~pos:p c name with
        | Some (_, Some (f, q))
          when q && starts_us (last_part name)
               && match c.cur_ns with Some cur -> not (is_prefix f.npath cur.npath) | None -> false ->
          private_error name f p
        | r ->
          let t, code = infer_entry ~user:true c (Option.map fst r) name p in
          Record.reference c p name
            (match r with Some (_, Some (f, _)) -> To_global (full_name f.npath (last_part name)) | _ -> To_prelude)
            t;
          (t, code)))
  end

and infer_entry ?(user = false) c entry name p : ty * Core.t =
  match entry with
  | Some E_pending -> Diag.internal (sf "`%s` is not inferred yet" name)
  | Some (E_ann sch) -> let t, _, _ = instantiate c.level sch in (open_rows c t, Lit Num.zero)
  | Some (E_def g) ->
    let t0, cons, _ = instantiate c.level g.gsch in
    let t = open_rows c t0 in
    if cons = [] then (t, Global (g.slot, p))
    else begin
      let args = List.map (fun (gr, ct) -> Core.Hole (add_ph c gr ct p).hole) cons in
      (t, App (Global (g.slot, p), args, p))
    end
  | Some (E_self s) ->
    let ph = new_ph ~depth:(List.length c.scope - 1) None s.stype p c.cur_dicts in
    s.refs <- ph :: s.refs;
    (s.stype, Hole ph.hole)
  | Some (E_group g) ->
    let t, _, _ = instantiate c.level g.gscheme in
    (t, Hole (add_ph c g t p).hole)
  | Some (E_tent tn) ->
    let t, _, _ = instantiate c.level tn.tgroup.gscheme in
    let ph = add_ph c tn.tgroup t p in
    tn.occ <- ph :: tn.occ;
    (t, Hole ph.hole)
  | None -> (
    match if user && hidden_initial c name then None else Prim_sigs.find name with
    | Some (sg, _) -> (open_rows c (prim_type c name sg), Prim (name, p))
    | None ->
      let key = strip_root name in
      if user && Desugar.SS.exists (fun x -> x = key || String.ends_with ~suffix:("." ^ key) x) c.ds.uncommon_fields
      then
        err p "E0446"
          (sf
             "there is no accessor `%s` (it is not created because the field is not shared by all constructors; use `case`)"
             name);
      let shown = strip_prelude key in
      let opt f = if user then f shown else None in
      match opt removed_name with
      | Some r -> err p "E0562" (sf "`%s` is not part of Ranuncula 0.16 (%s)" shown r)
      | None -> (
        match opt foreign_hint with
        | Some h -> err p "E0546" (sf "the name `%s` is not defined (%s)" shown h)
        | None -> (
          match opt (similar_name c) with
          | Some s -> err p "E0553" (sf "the name `%s` is not defined (did you mean `%s`?)" shown s)
          | None -> err p "E0447" (sf "the name `%s` is not defined" shown))))

(* `x <- e` in do: a Result in an Eff do is a Fail operation, decided when the definition's types are known *)
and infer_dobind c x =
  let tx, cx = infer c x in
  let later () =
    let out = fresh_var c.level in
    let h = Core.new_hole () in
    c.dobinds <- (out, tx, h, cx, E.pos x) :: c.dobinds;
    (out, Core.Hole h)
  in
  match prune tx with
  | TCon (d, [ _; _ ], _) when is_prelude_decl c "Result" d -> later ()
  | TVar _ -> later ()
  | _ -> (tx, cx)

(* handle c | E.op pats -> body ... *)
and infer_handle c (x : E.e) (arms : E.fharm list) p0 : ty * Core.t =
  let tc, cc = infer c x in
  let pure_arm = List.find_opt (fun (a : E.fharm) -> a.fop = "pure") arms in
  let op_arms = List.filter (fun (a : E.fharm) -> a.fop <> "pure") arms in
  (* arm, operation, effect, the effect's arguments, the operation's arguments and result *)
  let resolve (a : E.fharm) =
    let not_op () = err a.fop_pos "E0543" (sf "`%s` is not an operation of an effect" a.fop) in
    let scheme_type = function
      | E_ann s -> let t, _, _ = instantiate c.level s in t
      | E_def g -> let t, _, _ = instantiate c.level g.gsch in t
      | _ -> not_op ()
    in
    let known key e = if Hashtbl.mem c.ds.op_keys key then (key, scheme_type e) else not_op () in
    let key, t =
      match resolve_value_full ~pos:a.fop_pos c a.fop with
      | Some (e, Some (f, _)) -> known (full_name f.npath (last_part a.fop)) e
      | Some (e, None) -> known (strip_prelude a.fop) e
      | None -> (
        let key = strip_prelude a.fop in
        match Prim_sigs.find key with
        | Some (sg, _) when Prim_sigs.is_io_action key && not (hidden_initial c key) -> (key, prim_type c key sg)
        | _ -> not_op ())
    in
    let is_io_op = (not (Hashtbl.mem c.ds.op_keys key)) && Prim_sigs.is_io_action key in
    let ekey = before_last_dot key in
    let args, res = fun_params t in
    match prune res with
    | TCon (d, [ row; r ], _) when d == c.d.eff -> (
      let mine l =
        match prune l with
        | TCon (d, eargs, _) when if is_io_op then d == c.d.io else d.dname = ekey -> Some (d, eargs)
        | _ -> None
      in
      match List.find_map mine (fst (row_items row)) with
      | Some (e, eargs) ->
        let keep = List.concat_map free_vars eargs in
        let rig = ref [] in
        let f = function
          | TVar v when not (List.memq v keep) -> (
            match List.assq_opt v !rig with
            | Some r -> Some r
            | None ->
              let r = TRigid (new_rigid (if v.hint = "" then "a" else v.hint)) in
              rig := (v, r) :: !rig;
              Some r)
          | _ -> None
        in
        let args = List.map (copy_type f) args in
        (a, key, e, eargs, args, copy_type f r)
      | None -> Diag.internal "operation row")
    | _ -> not_op ()
  in
  let resolved = List.map resolve op_arms in
  let effects = ref [] in
  List.iter
    (fun ((a : E.fharm), _, e, eargs, _, _) ->
      match List.assq_opt e !effects with
      | Some args0 ->
        List.iter2
          (fun x y -> unify_at x y a.fop_pos "the arms of `handle` use the effect with different types")
          args0 eargs
      | None -> effects := !effects @ [ (e, eargs) ])
    resolved;
  let rho = fresh_var ~hint:"r" c.level in
  let all_handled e =
    e != c.d.io
    &&
    let ekey =
      match List.find_opt (fun (_, _, e1, _, _, _) -> e1 == e) resolved with
      | Some (_, k, _, _, _, _) -> before_last_dot k
      | None -> ""
    in
    List.for_all
      (fun k -> List.exists (fun (_, k1, _, _, _, _) -> k1 = k) resolved)
      (Option.value (Hashtbl.find_opt c.ds.effect_ops ekey) ~default:[])
  in
  let label (e, args) = tcon e args in
  let in_row = List.fold_right (fun ea acc -> text (label ea) acc) !effects rho in
  let out_row =
    List.fold_right (fun ea acc -> if all_handled (fst ea) then acc else text (label ea) acc) !effects rho
  in
  let a = fresh_var c.level in
  let b = fresh_var c.level in
  unify_at (tcon c.d.eff [ in_row; a ]) tc (E.pos x)
    "the value given to `handle` is not a computation with the effects of its arms";
  if pure_arm = None then unify b a;
  let out = tcon c.d.eff [ out_row; b ] in
  let arm_code (fn : E.e) ps =
    match fn with
    | Lam (_, body, _) ->
      let ids = List.map (fun _ -> fresh_id c) ps in
      push_frame c (F_lam (ps, ids));
      let tb, cb = infer c body in
      pop_frame c;
      let wrap = not (is_eff_type c tb) in
      unify_at (if wrap then b else out) tb (E.pos body)
        "the arm of `handle` has a different type from the result of `handle`";
      (Core.Lam (ids, cb), wrap)
    | _ -> Diag.internal "handle arm"
  in
  let op_codes =
    List.map
      (fun ((arm : E.fharm), key, _, _, args, r) ->
        let n = (match arm.ffn with Lam (ts, _, _) -> List.length ts | _ -> 0) - 1 in
        if n <> List.length args then
          err arm.fop_pos "E0544"
            (sf "the operation `%s` takes %d arguments, but the arm has %d patterns" arm.fop (List.length args) n);
        let code, wrap = arm_code arm.ffn (args @ [ tfun r out ]) in
        (key, code, wrap))
      resolved
  in
  let pure_code = Option.map (fun (arm : E.fharm) -> arm_code arm.ffn [ a ]) pure_arm in
  (out, Handle (cc, op_codes, pure_code, p0))

(* name @Type: fix the hole of the name's declaration to Type *)
and infer_at c e0 ty p : ty * Core.t =
  let rec chain (e : E.e) acc = match e with At (e1, t, _) -> chain e1 (t :: acc) | _ -> (e, acc) in
  let e, tys = chain e0 [ ty ] in
  match e with
  | Var (name, vp) ->
    let no_group () =
      err p "E0422" (sf "`@` can only follow a name with per-type implementations (`%s` is not one)" name)
    in
    let g, occ =
      match group_entry c name vp with
      | Some (E_group g) -> (g, None)
      | Some (E_tent tn) -> (tn.tgroup, Some tn)
      | _ -> no_group ()
    in
    let t, _, mapping = instantiate c.level g.gscheme in
    let hs = hole_vars g in
    if hs = [] then no_group ();
    let n = List.length hs in
    if n <> List.length tys then
      err p "E0564"
        (sf "`%s` has %d kinds of holes, so write a type after `@` for each of them, or none (`%s %s`)" name n name
           (holes_text n));
    List.iter2
      (fun h ty1 ->
        let at = conv_at_type c ty1 in
        unify_at (List.assq h mapping) at p (sf "the type after `@` does not fit the declaration of `%s`" name))
      hs tys;
    let ph = add_ph c g t vp in
    Option.iter (fun tn -> tn.occ <- ph :: tn.occ) occ;
    (t, Hole ph.hole)
  | _ -> err p "E0423" "`@` must follow a name"

(* a { } block: bindings see each other regardless of order; they are not generalized *)
and infer_letrec c entries body : ty * Core.t =
  List.iter (fun (n, np, _, _) -> if not (locally_bound c n) then warn_hides c n np) entries;
  let outer = c.level in
  c.level <- outer + 1;
  let frs =
    List.map
      (fun (n, np, ann, _) ->
        let mono =
          match ann with Some a -> conv_type c (Some c.def_vm) a | None -> fresh_var c.level
        in
        Record.local c np n mono;
        { bname = n; bpos = np; mono; bid = fresh_id c })
      entries
  in
  push_bind_frame c (F_group frs);
  let cs =
    List.map2
      (fun (n, _, ann, rhs) fr ->
        let t, code = infer c rhs in
        let rp = E.pos rhs in
        (match ann with
         | Some _ ->
           check_at fr.mono t rp (sf "the type of the definition of `%s` does not match its annotation" n)
         | None -> unify_at fr.mono t rp (sf "the types of the uses of `%s` do not match" n));
        (fr.bid, code))
      entries frs
  in
  c.level <- outer;
  let arr = Array.of_list entries in
  let index = Hashtbl.create 8 in
  Array.iteri (fun i (n, _, _, _) -> if not (Hashtbl.mem index n) then Hashtbl.replace index n i) arr;
  let succ =
    Array.map (fun (_, _, _, rhs) -> List.filter_map (Hashtbl.find_opt index) (free_names [] rhs [])) arr
  in
  List.iter
    (fun comp ->
      let cyclic = match comp with [ j ] -> List.mem j succ.(j) | _ -> true in
      if cyclic then
        List.iter (fun j -> let n, np, _, rhs = arr.(j) in c.self_checks <- (np, n, rhs) :: c.self_checks) comp)
    (sccs (Array.length arr) (Array.get succ));
  let tb, cb = infer c body in
  pop_bind_frame c;
  (tb, Let (cs, cb))

and local_def c name rhs body p : ty * Core.t =
  if (not c.in_prelude) && String.contains name '.' && name.[0] <> '#' then
    err p "E0449" (sf "the binding name `%s` must not contain `.`" name);
  if not (locally_bound c name) then warn_hides c name p;
  let outer = c.level in
  c.level <- outer + 1;
  let fr = { bname = name; bpos = p; mono = fresh_var c.level; bid = fresh_id c } in
  push_bind_frame c (F_bind fr);
  Record.local c p name fr.mono;
  let t, crhs = infer c rhs in
  c.level <- outer;
  unify_at fr.mono t (E.pos rhs) (sf "the types of the uses of `%s` do not match" name);
  let tb, cb = infer c body in
  pop_bind_frame c;
  (tb, Let ([ (fr.bid, crhs) ], cb))

(* ---- extern (reference "Extensions") ---- *)
and infer_extern c k =
  let x = List.nth c.ds.externs (List.length c.ds.externs - 1 - k) in
  let vm = new_vm 1 in
  let t = conv_type c (Some vm) x.ety in
  if vm.order <> [] then err x.epos "E0433" "`extern`: the type must be concrete (no type variables)";
  let params, ret0 = fun_params t in
  let io, ret =
    match prune ret0 with
    | TCon (d, [ row; r ], _) when d == c.d.eff -> (
      match row_items row with
      | [ l ], tail
        when (match prune l with TCon (d, _, _) -> d == c.d.io | _ -> false) && prune tail = TEmpty ->
        (true, r)
      | _ -> err x.epos "E0539" "`extern`: a function with effects is declared with the type `Eff {Io} a`")
    | r -> (false, r)
  in
  if params = [] && not io then
    err x.epos "E0434" "`extern`: the type must be a function type or a non-function `Io a`";
  let seen = Hashtbl.create 8 in
  let rec xty depth t1 : Extern.xty =
    if depth > 200 then err x.epos "E0431" "`extern`: the type is nested too deeply";
    match prune t1 with
    | TCon (d, [], _) when d == c.d.num -> XNum
    | TCon (d, [], _) when d == c.d.float -> XFloat
    | TCon (d, [], _) when d == c.d.text -> XText
    | TCon (d, [], _) when d == c.d.bytes -> XBytes
    | TCon (d, args, _) as t when d.is_sum -> (
      let key = show t in
      match Hashtbl.find_opt seen key with
      | Some s -> XSum s
      | None ->
        let s : Extern.xsum = { ctors = [||] } in
        Hashtbl.replace seen key s;
        let infos =
          match Hashtbl.find_opt c.ds.sum_table d.dname with
          | Some i -> List.map (fun (n, _, _) -> ctor_info c (Hashtbl.find c.ctor_tbl n)) i.ctors
          | None -> []
        in
        s.ctors <-
          Array.of_list
            (List.map2 (fun i fs -> (i, List.map (fun f -> xty (depth + 1) (subst_params f args)) fs)) infos d.ctors);
        XSum s)
    | t ->
      err x.epos "E0432"
        (sf "`extern`: only Num, Bytes, Float, Text and types defined with `type` can be passed (`%s` cannot)" (show t))
  in
  let args = List.map (xty 0) params in
  let ret = xty 0 ret in
  let file = x.efile in
  let m =
    match Extern.load file (Platform.join !Extern.base_dir file) with
    | Ok m -> m
    | Error (code, msg) -> err x.epos code ("`extern`: " ^ msg)
  in
  (match List.find_opt (fun (mn, _) -> mn <> "wasi_snapshot_preview1") m.info.imports with
  | Some (mn, n) ->
    err x.epos "E0435"
      (sf "`extern`: the module `%s` imports `%s.%s`, which cannot be provided (only WASI 0.1 imports are provided)" file mn n)
  | None -> ());
  if m.info.imports <> [] && not io then
    err x.epos "E0436"
      (sf "`extern`: the module `%s` has imports, so `%s` must be declared with an Io return type" file x.efull);
  List.iter
    (fun f ->
      if not (Wasm_host.has m f) then
        err x.epos "E0437" (sf "`extern`: the module `%s` does not export the function `%s`" file f))
    [ x.efn; "alloc" ];
  let key = sf "#extern:%d" k in
  Hashtbl.replace Extern.specs key { m; shown = file; what = x.efull; fname = x.efn; args; ret; io };
  (t, Core.Prim (key, x.epos))

(* ---- what is decided at the end of a definition ---- *)
let rec head_var t = match prune t with TApp (f, _, _) -> head_var f | TVar _ -> true | _ -> false

let process_dobinds c =
  let result = match prelude_decl c "Result" with Some d -> d | None -> Diag.internal "Result" in
  let same = "the lines of `do` have different types" in
  let resolve_one (out, tx, (h : Core.hole), cx, p) =
    match prune tx with
    | TCon (d, ([ _; a ] as args), _) when d == result ->
      if head_var out then unify_at out (tcon c.d.eff [ fresh_var c.level; a ]) p same;
      if is_eff_type c out then begin
        let tf, cf = infer c (Var (prelude_prefix ^ "Fail.from-result", p)) in
        unify_at tf
          (tfun (tcon result args) out)
          p "`<-` on a Result in an Eff `do`: the failure type differs from the other `Fail` of the `do`";
        h.target <- App (cf, [ cx ], p)
      end
      else begin
        unify_at out (tcon result args) p same;
        h.target <- cx
      end
    | _ ->
      unify_at out tx p same;
      h.target <- cx
  in
  let is_var (_, tx, _, _, _) = match prune tx with TVar _ -> true | _ -> false in
  let rec go items =
    if items <> [] then begin
      let progress = ref false in
      let next =
        List.filter (fun item -> is_var item || (resolve_one item; progress := true; false)) items
      in
      if !progress then begin apps_loop c; go next end
      else List.iter (fun item -> resolve_one item; apps_loop c) next
    end
  in
  let items = List.rev c.dobinds in
  c.dobinds <- [];
  go items

(* ---- values of (has ...) types ---- *)
let rec coerce c t0 u0 code p dep : Core.t =
  let t = prune t0 and u = prune u0 in
  let mismatch u t = flow_at u t p "the value does not fit the type written in the annotation" in
  let plain () = mismatch u t; code in
  if not (has_inside c u) then plain ()
  else
    match (t, u) with
    | TVar _, _ -> plain ()
    | _ when same_type t u -> code
    | TCon (d1, [], _), TCon (d2, [], _) when has_groups c d1 <> None && has_groups c d2 <> None ->
      let gs1 = Option.get (has_groups c d1) in
      let idx =
        List.map
          (fun g ->
            let rec find i = function
              | [] ->
                err p "E0559" (sf "a value of the type `%s` cannot be used as `%s`: it has no `%s`" d1.dname d2.dname g.gname)
              | x :: r -> if x == g then i else find (i + 1) r
            in
            string_of_int (find 1 gs1))
          (Option.get (has_groups c d2))
      in
      App (Prim ("#has-narrow:" ^ String.concat "," idx, p), [ code ], p)
    | _, TCon (d, [], _) when has_groups c d <> None ->
      let impls =
        List.map
          (fun g ->
            let gt, _, mapping = instantiate c.level g.gscheme in
            (match List.find_opt (fun (v, _) -> is_hole_var v) mapping with Some (_, hv) -> unify hv t | None -> ());
            let ph = new_ph ~depth:dep (Some g) gt p c.cur_dicts in
            ph.packing <- Some (d.dname, t);
            c.pending <- ph :: c.pending;
            Core.Hole ph.hole)
          (Option.get (has_groups c d))
      in
      App (Prim (sf "#has-pack:%d" (List.length impls + 1), p), code :: impls, p)
    | TCon (d1, targs, _), TCon (d2, uargs, _) when d1 == d2 ->
      let via ?ty helper : Core.t =
        let g =
          match prelude_value c helper with Some (E_def g) -> g | _ -> Diag.internal ("missing " ^ helper)
        in
        let ht = match ty with Some t -> t | None -> let t, _, _ = instantiate c.level g.gsch in t in
        let ps, r = fun_params ht in
        let fs, tv = split_last ps in
        mismatch tv t;
        mismatch r u;
        let fcodes =
          List.map
            (fun f ->
              match prune f with
              | TFun (a, b, _) ->
                let id = fresh_id c in
                Core.Lam ([ id ], coerce c a b (Local (id, p)) p (dep + 1))
              | _ -> Diag.internal "coerce")
            fs
        in
        App (Global (g.slot, p), fcodes @ [ code ], p)
      in
      let is n = is_prelude_decl c n d1 in
      if is "List" then via "#has-list"
      else if is "Maybe" then via "#has-maybe"
      else if is "Result" then via "#has-result"
      else if is "Pair" then via "#has-pair"
      else if d1 == c.d.array then via "#has-array"
      else if d1 == c.d.map then via "#has-map"
      else if d1 == c.d.eff then begin
        match (targs, uargs) with
        | [ trow; _ ], [ urow; _ ] -> (
          let fail_of r =
            List.find_map
              (fun l ->
                match prune l with TCon (fd, [ x ], _) when is_prelude_decl c "Fail" fd -> Some (fd, x) | _ -> None)
              (fst (row_items r))
          in
          let t_open = match prune (snd (row_items trow)) with TVar _ -> true | _ -> false in
          match fail_of urow with
          | Some (fd, x) when has_inside c x && (fail_of trow <> None || t_open) ->
            let v () = fresh_var c.level in
            let e1 = v () and f1 = v () and a1 = v () and b1 = v () and r1 = v () in
            let eff e a = tcon c.d.eff [ text (tcon fd [ e ]) r1; a ] in
            via ~ty:(fun_chain [ tfun e1 f1; tfun a1 b1; eff e1 a1 ] (eff f1 b1)) "#has-eff"
          | _ -> via "#has-eff-map")
        | _ -> plain ()
      end
      else plain ()
    | _ -> plain ()

let process_coercions c =
  let l = List.rev c.coercions in
  c.coercions <- [];
  List.iter
    (fun (t0, u, (h : Core.hole), c0, p, dep, is_bind) ->
      let t, code =
        match prune t0 with
        | TCon (d, ([ _; _ ] as args), _) when is_bind && is_prelude_decl c "Result" d ->
          if head_var u then
            unify_at u (tcon c.d.eff [ fresh_var c.level; fresh_var c.level ]) p "the lines of `do` have different types";
          if is_eff_type c u then begin
            let g =
              match prelude_value c "Fail.from-result" with
              | Some (E_def g) -> g
              | _ -> Diag.internal "Fail.from-result"
            in
            let ft, _, _ = instantiate c.level g.gsch in
            let out = fresh_var c.level in
            unify_at ft (tfun (tcon d args) out) p "`<-` on a Result in an Eff `do`";
            (open_rows c out, Core.App (Global (g.slot, p), [ c0 ], p))
          end
          else (t0, c0)
        | _ -> (t0, c0)
      in
      h.target <- coerce c t u code p dep)
    l

(* end of inferring a definition: an undecided head is a function type *)
let resolve_apps c =
  apps_loop c;
  if c.dobinds <> [] then begin process_dobinds c; apps_loop c end;
  if c.coercions <> [] then begin process_coercions c; apps_loop c end;
  check_self_refs c
