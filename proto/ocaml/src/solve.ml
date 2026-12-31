(* Instance selection (reference "Type-directed instance selection") and the checking of top-level definitions,
   implementations and annotated definitions. *)
open Types
open Base
module E = Fcore

let group_of p = match p.pgroup with Some g -> g | None -> Diag.internal "group of a hole"
let try_unify f = try f (); true with Unify_fail -> false

(* run f and undo what it bound *)
let trial f =
  let m = mark () in
  let r = f () in
  rollback m;
  r

let candidates c g t =
  List.filter
    (fun i -> trial (fun () -> try_unify (fun () -> unify (instantiate_ty c.level i.ischeme.sty) t)))
    (all_insts g)

(* whether some instance unifies with the required type t (rigid type variables count as type variables) *)
let unifiable_any c g t =
  List.exists
    (fun i ->
      trial (fun () ->
          try_unify (fun () ->
              let rs = ref [] in
              let t1 =
                copy_type
                  (function
                    | TRigid r -> (
                      match List.assq_opt r !rs with
                      | Some v -> Some v
                      | None -> let v = fresh_var c.level in rs := (r, v) :: !rs; Some v)
                    | _ -> None)
                  t
              in
              unify (instantiate_ty c.level i.ischeme.sty) t1)))
    (all_insts g)

(* instances of which the required type t is a specialization (t's type variables are fixed while matching) *)
let matching c g t =
  let fixed = List.map (fun v -> (v, TRigid (new_rigid "t"))) (free_vars t) in
  let t1 = if fixed = [] then t else copy_type (function TVar v -> List.assq_opt v fixed | _ -> None) t in
  List.filter
    (fun i -> trial (fun () -> try_unify (fun () -> unify (instantiate_ty c.level i.ischeme.sty) t1)))
    (all_insts g)

let short_group_name n =
  match String.rindex_opt n '.' with
  | Some k when k + 1 < String.length n -> String.sub n (k + 1) (String.length n - k - 1)
  | _ -> n

let self_code c slot k frame p : Core.t =
  if k = 0 then Global (slot, p)
  else App (Global (slot, p), List.init k (fun i -> Core.Local (dict_id c frame i, p)), p)

(* a body taking k dictionary arguments *)
let wrap_body c k body frame : Core.t = if k = 0 then body else Lam (List.init k (dict_id c frame), body)
let rigid_deferable sks t = List.exists (fun r -> List.memq r sks) (rigids t) && free_vars t = []

let subs_of p cons =
  List.map
    (fun (g, ct) ->
      let q = new_ph ~depth:(p.depth + 1) (Some g) ct p.ppos p.frame in
      q.packing <- p.packing;
      q)
    cons

let inst_code inst subs p : Core.t =
  if subs = [] then Global (inst.islot, p)
  else App (Global (inst.islot, p), List.map (fun s -> Core.Hole s.hole) subs, p)

(* whether instance o uses itself at the same type (rigid type variables unchanged) *)
let self_match c o t =
  trial (fun () ->
      try
        let it, _, mapping = instantiate c.level { sty = o.ischeme.sty; cons = [] } in
        unify it t;
        List.for_all2
          (fun g sk ->
            match List.assq_opt g mapping with
            | Some v -> ( match prune v with TRigid r -> r == sk | _ -> false)
            | None -> true)
          o.gens o.skolems
      with Unify_fail -> false)

let is_owner owner inst = match owner with Some o -> o == inst | None -> false

let rec commit c p inst owner : ph list =
  if inst.state = Pending then finalize_instance c inst;
  let gname = (group_of p).gname in
  if inst.state = Solving && not (is_owner owner inst) then begin
    (* instances using each other: resolve with the dictionary arguments found in the previous round *)
    let it, cons, _ = instantiate c.level inst.ischeme in
    unify it p.pty;
    let subs = subs_of p cons in
    p.hole.target <- inst_code inst subs p.ppos;
    subs
  end
  else if inst.state = Solving then begin
    let it, _, mapping = instantiate c.level { sty = inst.ischeme.sty; cons = [] } in
    unify it p.pty;
    List.iter2
      (fun g sk ->
        match List.assq_opt g mapping with
        | Some v when (match prune v with TRigid r -> r != sk | _ -> true) ->
          err p.ppos "E0461"
            (sf
               "inside an implementation of `%s`, it cannot call itself at a different type (polymorphic recursion; see the reference section on polymorphic recursion)"
               gname)
        | _ -> ())
      inst.gens inst.skolems;
    inst.self_refs <- p :: inst.self_refs;
    []
  end
  else begin
    let it, cons, _ = instantiate c.level inst.ischeme in
    unify it p.pty;
    let subs = subs_of p cons in
    List.iter
      (fun s ->
        if s.depth > max_depth then
          err p.ppos "E0462"
            (sf
               "resolving the implementation of `%s` does not terminate (the type required by the implementation is not smaller than the original type)"
               (group_of s).gname))
      subs;
    p.hole.target <- inst_code inst subs p.ppos;
    subs
  end

(* Resolve constraints: a concrete type chooses an instance; one with type variables left becomes a dictionary
   argument. Gives the deferred constraints *)
and solve c phs deferable owner : (group * ty) list =
  let deferred = ref [] in
  let defer g t =
    let rec find i = function
      | [] -> deferred := !deferred @ [ (g, t) ]; i
      | (g1, t1) :: r -> if g1 == g && same_type t1 t then i else find (i + 1) r
    in
    find 0 !deferred
  in
  let rec process p =
    let g = group_of p in
    let t = p.pty in
    let gn = g.gname in
    let fail code msg = err p.ppos code msg in
    let use_owner =
      match owner with Some o when List.memq o (all_insts g) && self_match c o t -> Some o | _ -> None
    in
    match use_owner with
    | Some o -> ignore (commit c p o owner)
    | None -> (
      let var_headed =
        trial (fun () ->
            let a, _, mapping0 = instantiate c.level g.gscheme in
            try
              unify a t;
              let mapping =
                match List.filter (fun (v, _) -> is_hole_var v) mapping0 with [] -> mapping0 | hs -> hs
              in
              List.exists (fun (_, v) -> match prune v with TVar _ | TRigid _ -> true | _ -> false) mapping
            with Unify_fail -> true)
      in
      if var_headed then begin
        let n = List.length (hole_vars g) in
        if n > 1 then
          fail "E0565"
            (sf
               "`%s`: the types of its holes are not all decided here (the type is `%s`); write them with `@`, such as `%s %s`, or write the type of the argument (`(x Num)` in the parameters of the lambda)"
               gn (show t) (short_group_name gn) (Infer.holes_text n));
        if not (unifiable_any c g t) then
          fail "E0463"
            (sf "no implementation of `%s` matches the type `%s` (it matches none of the implementation types)" gn
               (show t));
        if deferable t then p.hole.target <- Local (dict_id c p.frame (defer g t), p.ppos)
        else
          fail "E0464"
            (sf "`%s`: type variables remain in the type `%s`, so no implementation can be selected" gn (show t))
      end
      else
        match matching c g t with
        | [ inst ] -> List.iter process (commit c p inst owner)
        | [] ->
          if candidates c g t <> [] then
            fail "E0465"
              (sf
                 "`%s`: the type `%s` is not an instance of any implementation type, so no implementation can be selected"
                 gn (show t));
          no_implementation c p g t
        | cs ->
          fail "E0467"
            (sf "`%s`: the type `%s` matches %d implementations, and one cannot be chosen" gn (show t)
               (List.length cs)))
  in
  List.iter process (List.filter (fun p -> (not p.is_self) && p.hole.target = Core.Unset) (List.rev phs));
  !deferred

and no_implementation c p g t =
  let gn = g.gname in
  let kind, h =
    trial (fun () ->
        let a, _, mapping = instantiate c.level g.gscheme in
        try
          unify a t;
          match List.filter (fun (v, _) -> is_hole_var v) mapping with
          | [ (_, h) ] ->
            let kind =
              match prune h with TCon (d, _, _) when d == c.d.eff -> "eff" | TFun _ -> "fun" | _ -> "other"
            in
            (kind, show h)
          | _ -> ("other", show t)
        with Unify_fail -> ("other", show t))
  in
  let fail code msg = err p.ppos code msg in
  match (p.packing, kind) with
  | Some (hs, vt), _ ->
    let vts = show vt in
    if vts = h then fail "E0560" (sf "`%s` has no implementation of `%s`, so it cannot be packed as `%s`" h gn hs)
    else
      fail "E0561" (sf "`%s` has no implementation of `%s`, which `%s` needs to be packed as `%s`" h gn vts hs)
  | None, "eff" ->
    fail "E0552"
      (sf
         "`%s` has no implementation for the type `%s` (an `Eff` value is a computation, not its result: take its result with `<-` in a `do`)"
         gn h)
  | None, "fun" when gn = "inspect" || gn = "display" ->
    fail "E0554" (sf "`%s` has no implementation for the function type `%s` (is an argument missing?)" gn h)
  | None, _ when h = "Text" && gn = "+" ->
    fail "E0568" "`+` adds only numbers (A68-27): join texts with `cat`"
  | None, _ when h = "Text" && (gn = "List.sum" || gn = "Array.sum") ->
    fail "E0569" (sf "`%s` has no implementation for the type `Text`: join texts with `Text.join \"\"`" gn)
  | None, _ -> fail "E0466" (sf "`%s` has no implementation for the type `%s`" gn h)

and finalize_instance c inst =
  if inst.state = Pending then begin
    inst.state <- Solving;
    let deferred = solve c inst.ipending (rigid_deferable inst.skolems) (Some inst) in
    let pairs = List.combine inst.skolems inst.gens in
    inst.ischeme.cons <- List.map (fun (g, t) -> (g, replace_rigids pairs t)) deferred;
    let k = List.length deferred in
    set_code c inst.islot (wrap_body c k inst.ibody inst.iframe);
    List.iter (fun p -> p.hole.target <- self_code c inst.islot k p.frame p.ppos) inst.self_refs;
    inst.state <- Done
  end

(* the generalized variables with rigid ones in their place; named ones can be used in the body's types *)
let make_rigids c gens =
  let rig = List.map (fun g -> (g, new_rigid (if g.hint = "" then "a" else g.hint))) gens in
  List.iter (fun (g, r) -> if g.hint <> "" then c.def_vm.vars <- (g.hint, TRigid r) :: c.def_vm.vars) rig;
  rig

let with_rigids rig t =
  copy_type (function TVar v -> Option.map (fun r -> TRigid r) (List.assq_opt v rig) | _ -> None) t

(* check an instance body; the instance type's variables are fixed (rigid) throughout the body *)
let infer_instance c inst rhs what =
  begin_def c;
  let rig = make_rigids c inst.gens in
  let inst_t = with_rigids rig inst.ischeme.sty in
  let t, code = Infer.infer c rhs in
  check_at inst_t t (E.pos rhs) what;
  Infer.resolve_apps c;
  inst.skolems <- List.map snd rig;
  inst.ipending <- c.pending;
  inst.ibody <- code;
  inst.iframe <- c.cur_dicts;
  inst.state <- Pending;
  inst.self_refs <- [];
  end_def c

let many_holes_constraint n np =
  err np "E0566" (sf "`where ... has %s`: `%s` has two or more kinds of holes, so it cannot be a constraint (A58)" n n)

(* constraints of an annotation (`where a has inspect`): every implementation the body needs through a type variable of
   the annotation must be declared *)
let check_constraints c name (declared : Syntax.where list) deferred p =
  let decl =
    List.concat_map
      (fun (w : Syntax.where) ->
        List.map
          (fun (n, np) ->
            match group_named c n with
            | Some g -> if List.length (hole_vars g) > 1 then many_holes_constraint n np; (w.wv, g)
            | None ->
              err np "E0426" (sf "`where ... has %s`: `%s` is not a name with per-type implementations" n n))
          w.names)
      declared
  in
  List.iter
    (fun (g, ct) ->
      let hole =
        trial (fun () ->
            try
              let a, _, mapping = instantiate c.level g.gscheme in
              unify a ct;
              List.find_map (fun (v, t) -> if is_hole_var v then Some (prune t) else None) mapping
            with Unify_fail -> None)
      in
      match hole with
      | Some (TRigid r) | Some (TApp (TRigid r, _, _)) ->
        let v1 = r.rname in
        if not (List.exists (fun (v2, g2) -> v2 = v1 && g2 == g) decl) then begin
          let short = last_part g.gname in
          err p "E0425"
            (sf "`%s` uses `%s` for the type variable `%s`, so its annotation needs `where %s has %s`" name short v1 v1
               short)
        end
      | _ -> ())
    deferred

(* an annotated name definition: annotation type variables are fixed throughout the body *)
let infer_poly ?(poly_rec = false) ?(declared = []) ?ctor_code c name gname ann rhs slot set_entry : gdef =
  List.iter
    (fun (w : Syntax.where) ->
      List.iter
        (fun (n, np) ->
          match group_named c n with
          | Some g when List.length (hole_vars g) > 1 -> many_holes_constraint n np
          | _ -> ())
        w.names)
    declared;
  begin_def c;
  let tn = { tgroup = { gname = name; gscheme = ann; gparent = None; gns = None; insts = [] }; occ = [] } in
  if not poly_rec then set_entry (E_tent tn);
  let _, _, mapping = instantiate c.level ann in
  let rig = make_rigids c (List.map fst mapping) in
  let inst_t = with_rigids rig ann.sty in
  let t, code = Infer.infer c rhs in
  let rp = E.pos rhs in
  check_at inst_t t rp (sf "the type of the definition of `%s` does not match its annotation" name);
  Infer.resolve_apps c;
  List.iter
    (fun p ->
      c.pending <- List.filter (fun q -> q != p) c.pending;
      p.is_self <- true;
      unify_at p.pty inst_t p.ppos (sf "the types of the recursive uses of `%s` do not match" name))
    tn.occ;
  let deferred = solve c c.pending (rigid_deferable (List.map snd rig)) None in
  check_constraints c name declared deferred rp;
  let pairs = List.map (fun (g, r) -> (r, g)) rig in
  let cons = List.map (fun (g, ct) -> (g, replace_rigids pairs ct)) deferred in
  let k = List.length deferred in
  List.iter (fun p -> p.hole.target <- self_code c slot k p.frame p.ppos) tn.occ;
  let frame = c.cur_dicts in
  end_def c;
  set_code c slot (match ctor_code with Some cc when k = 0 -> cc | _ -> wrap_body c k code frame);
  let g = { name = gname; slot; gsch = { sty = ann.sty; cons } } in
  set_entry (E_def g);
  g

(* overlapping instances (reference "Coherence") *)
let overlap_check name target itype p =
  List.iter
    (fun o ->
      if alpha_eq o.ischeme.sty itype then
        err p "E0469"
          (sf "`%s` has two implementations for the type `%s` (see the reference section on coherence)" name
             (show itype));
      let overlap =
        trial (fun () ->
            try_unify (fun () ->
                let a = instantiate_ty 1 o.ischeme.sty in
                unify a (instantiate_ty 1 itype)))
      in
      if overlap then
        err p "E0470"
          (sf
             "`%s`: the implementation `%s` overlaps with the implementation `%s` (see the reference section on coherence)"
             name (show itype) (show o.ischeme.sty)))
    target

(* a declaration with holes *)
let declaration_scheme c ty p =
  let a = annotation_scheme c ty in
  if not (List.exists is_hole_var (gen_vars_of a.sty)) then
    err p "E0471" "a declaration of a name with per-type implementations needs a hole like `_a`";
  a

(* the type of an implementation `name @T`: the declaration with its hole replaced by T *)
let impl_type c g (ty : E.e) p =
  let vm = new_vm generic in
  let tys = match ty with App (Var ("#ats", _), ts, _) -> ts | _ -> [ ty ] in
  List.iter
    (function
      | (E.Var (n, np) | E.App (Var (n, np), _, _)) when not (is_type_name n) ->
        err np "E0424" (sf "`@` takes a type, not the type variable `%s`" n)
      | _ -> ())
    tys;
  let ts = List.map (conv_type ~partial:true c (Some vm)) tys in
  let hs = hole_vars g in
  let n = List.length hs in
  if n = 0 then
    err p "E0422" (sf "`@` can only follow a name with per-type implementations (`%s` is not one)" g.gname);
  if n <> List.length ts then
    err p "E0563"
      (sf
         "the declaration of `%s` has %d kinds of holes, so its implementation is written with %d types after `@` (`%s %s: ...`)"
         g.gname n n (short_group_name g.gname) (Infer.holes_text n));
  List.iter2
    (fun h t ->
      let ok =
        trial (fun () ->
            let _, _, mapping = instantiate 1 g.gscheme in
            try_unify (fun () ->
                match List.assq_opt h mapping with
                | Some hv ->
                  unify hv
                    (copy_type (function TVar v when v.level = generic -> Some (fresh_var 1) | _ -> None) t)
                | None -> raise Unify_fail))
      in
      if not ok then err p "E0428" (sf "the type `%s` does not fit the hole of `%s`" (show t) g.gname))
    hs ts;
  let pairs = List.combine hs ts in
  copy_type (function TVar v -> List.assq_opt v pairs | _ -> None) g.gscheme.sty

(* the constraints left in definitions without annotation: a type variable that is not generalized is ambiguous *)
let check_ambiguous deferred p =
  List.iter
    (fun (g, ct) ->
      if List.exists (fun (v : tvar) -> v.level <> generic) (free_vars ct) then
        err p "E0468"
          (sf
             "`%s`: the type `%s` is ambiguous, so no implementation can be selected (write `%s @Type` to choose one)"
             g.gname (show ct) (short_group_name g.gname)))
    deferred

(* a definition or a group of definitions without annotation: name, right side, slot, code of a constructor, and what
   to do with its entry *)
type plain = { pname : string; pfull : string; prhs : E.e; pslot : string; pctor : Core.t option; pset : entry -> unit;
               penter : unit -> unit }

let infer_plains c (group : plain list) p0 : gdef list =
  begin_def c;
  let ents = List.map (fun p -> (p, { stype = fresh_var 1; refs = [] })) group in
  List.iter (fun (p, e) -> p.pset (E_self e)) ents;
  let results =
    List.map
      (fun (p, e) ->
        p.penter ();
        let t, code = Infer.infer c p.prhs in
        (p, e, t, code))
      ents
  in
  Infer.resolve_apps c;
  List.iter
    (fun (p, e, t, _) ->
      unify_at e.stype t (E.pos p.prhs)
        (sf
           "the types of the recursive uses of `%s` do not match (a recursive function that takes a sum type value needs a type annotation)"
           p.pname))
    results;
  let deferred = solve c c.pending (fun t -> List.exists (fun (v : tvar) -> v.level > 0) (free_vars t)) None in
  close_rows c (List.map (fun (_, _, t, _) -> t) results @ List.map snd deferred);
  List.iter (fun (_, _, t, _) -> generalize t 0) results;
  check_ambiguous deferred p0;
  let k = List.length deferred in
  let frame = c.cur_dicts in
  let gs =
    List.map
      (fun (p, e, t, code) ->
        List.iter (fun ph -> ph.hole.Core.target <- self_code c p.pslot k ph.frame ph.ppos) e.refs;
        set_code c p.pslot (match p.pctor with Some cc when k = 0 -> cc | _ -> wrap_body c k code frame);
        let g = { name = p.pfull; slot = p.pslot; gsch = { sty = t; cons = deferred } } in
        p.pset (E_def g);
        g)
      results
  in
  end_def c;
  gs
