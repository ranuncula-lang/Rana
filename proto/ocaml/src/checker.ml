(* The type checker: Hindley-Milner inference with levels, per-type implementations chosen by type (dictionary passing
   where type variables remain), effect rows, and the translation into the core language. The prelude is checked first,
   then the namespaces of the program. *)
open Desugar
open Types
open Base
module E = Fcore

(* ---- constructors: their run-time form ---- *)
let ctor_info c (x : ctor_entry) : Value.ctor =
  match Hashtbl.find_opt c.ctor_infos x.full with
  | Some i -> i
  | None ->
    let strict = Option.value (List.nth_opt x.tinfo.strict x.index) ~default:[] in
    let i : Value.ctor =
      { cname = x.full; type_name = x.tinfo.full; tag = x.index; arity = x.carity; fields = x.cfields; strict }
    in
    Hashtbl.replace c.ctor_infos x.full i;
    i

(* the code of a constructor: a constant or a function; strict fields are evaluated first *)
let ctor_code c x p : Core.t =
  let ci = ctor_info c x in
  if not (Value.any_strict ci) then Con (ci, p)
  else begin
    let ids = List.init ci.arity (fun _ -> fresh_id c) in
    let made = Core.App (Con (ci, p), List.map (fun i -> Core.Local (i, p)) ids, p) in
    Lam
      ( ids,
        List.fold_right2
          (fun id s acc -> if s then Core.App (Prim ("#strict", p), [ Local (id, p); acc ], p) else acc)
          ids ci.strict made )
  end

(* ==== the prelude: the binding sequence in order ==== *)
let check_prelude c items =
  Expand.build_ctor_tbl c;
  Hashtbl.iter (fun _ x -> ignore (ctor_info c x)) c.ctor_tbl;
  let anns = Hashtbl.create 512 in
  let waiting = Hashtbl.create 16 in
  let set n e = Hashtbl.replace c.globals n e in
  let rec item x =
    match x with
    | XType (n, rhs, _) -> define_type c n rhs
    | XDecl (n, ty, p) ->
      let a = Solve.declaration_scheme c ty p in
      set n (E_group { gname = n; gscheme = a; gparent = None; gns = None; insts = [] });
      let w = Option.value (Hashtbl.find_opt waiting n) ~default:[] in
      Hashtbl.remove waiting n;
      List.iter item (List.rev w)
    | XAnn (n, ty, _, cons) -> Hashtbl.replace anns n (annotation_scheme c ty, cons)
    | XDef (n, rhs0, p) -> (
      let rhs = Expand.nexp c [] rhs0 in
      let slot () = new_slot c ("prelude:" ^ n) in
      match Hashtbl.find_opt anns n with
      | Some (a, declared) ->
        let slot = slot () in
        let ctor_code =
          match Hashtbl.find_opt c.ctor_tbl n with
          | Some x when x.tinfo.path = None -> Some (ctor_code c x p)
          | _ -> None
        in
        ignore (Solve.infer_poly ~declared ?ctor_code c n n a rhs slot (set n))
      | None ->
        warn_hides c n (E.pos rhs);
        ignore
          (Solve.infer_plains c
             [ { pname = n; pfull = n; prhs = rhs; pslot = slot (); pctor = None; pset = set n; penter = ignore } ]
             (E.pos rhs)))
    | XImpl (n, ty, rhs, p, derived) -> (
      match Hashtbl.find_opt c.globals n with
      | Some (E_group g) ->
        let rhs = Expand.nexp c [] rhs in
        let itype = Solve.impl_type c g ty p in
        let inst = new_instance g itype (new_slot c (sf "%s @%s" g.gname (show itype))) in
        Solve.overlap_check g.gname g.insts itype p;
        g.insts <- g.insts @ [ inst ];
        Solve.infer_instance c inst rhs (sf "the type of the implementation of `%s` does not match" g.gname);
        c.level <- 1;
        Solve.finalize_instance c inst;
        c.level <- 0
      | None when derived <> None ->
        Hashtbl.replace waiting n (x :: Option.value (Hashtbl.find_opt waiting n) ~default:[])
      | _ ->
        err p "E0477"
          (sf "`%s` is not a name with per-type implementations (declare it with a hole, like `%s: _a -> Text`)" n n))
    | XEffect (n, k, _) -> define_effect c n k
    | XSub _ | XDeprecated _ -> ()
  in
  List.iter item items;
  if Hashtbl.length waiting > 0 then Diag.internal "a derived implementation has no declaration in the prelude";
  c.in_prelude <- false

(* ==== user programs ==== *)
type def = {
  dname : string;
  drhs : E.e;
  dpos : pos;           (* where it is named; for annotated definitions the right side *)
  dns : ns;
  dslot : string;
  dctor : Core.t option;
  dann : (scheme * Syntax.where list) option;
  dgen : bool;          (* made from a type definition *)
  mutable gdef : gdef option;
}

type inst_item = { irhs : E.e; ins : ns; inst : instance; iname : string }
type item = I_def of def | I_inst of inst_item | I_decl of group

type result = { entry : (string * pos) option; inspect_slot : string option; server : bool }

let scheme_text s =
  let names = new_names () in
  let t = show ~names s.sty in
  if s.cons = [] then t
  else
    t ^ "   ;; required implementations: "
    ^ String.concat ", " (List.map (fun (g, ct) -> g.gname ^ ": " ^ show ~names ct) s.cons)

(* the type of a name of the prelude, as `rana check` shows types *)
let prelude_type c name =
  match prelude_value c name with
  | Some (E_def g) -> Some (scheme_text g.gsch)
  | Some (E_group g) -> Some (scheme_text g.gscheme)
  | Some (E_ann s) -> Some (scheme_text s)
  | _ -> None

let not_a_group n shown p =
  err p "E0477"
    (sf "`%s` is not a name with per-type implementations (declare it with a hole, like `%s: _a -> Text`)" shown n)

(* ---- the tree of namespaces ---- *)
let build_namespaces c nss =
  let out = ref [] in
  let rec build parent (x : xns) =
    if List.mem x.nsname core_type_names then
      err x.nspos "E0508" (sf "`%s` is a core type of the language and cannot be the name of a namespace" x.nsname);
    if Hashtbl.mem parent.nchildren x.nsname then
      err x.nspos "E0454" (sf "there are two namespaces named `%s`" (dotted x.nspath));
    let ns = new_ns x.nspath (Some parent) in
    Hashtbl.replace parent.nchildren x.nsname ns;
    out := (ns, x) :: !out;
    List.iter (function XSub s -> build ns s | _ -> ()) x.items
  in
  List.iter (build c.root) nss;
  List.iter
    (fun (x : xns) ->
      if SS.mem x.nsname initial_namespaces then
        warn c x.nspos "W0005"
          (sf
             "the namespace `%s` hides the namespace `%s` of the initial environment (`%s.x` refers to names in this namespace)"
             x.nsname x.nsname x.nsname))
    nss;
  List.rev !out

(* ---- type definitions: all registered first so they can refer to each other ---- *)
let register_types c ns_list =
  let sums = ref [] in
  List.iter
    (fun (ns, (x : xns)) ->
      let twice n p =
        if Hashtbl.mem ns.ntypes n then err p "E0419" (sf "the type `%s` is defined twice in the same namespace" n)
      in
      List.iter
        (function
          | XType (n, rhs, p) ->
            check_reserved n p;
            if hides_prelude_type c n then
              warn c p "W0003"
                (sf "the type `%s` hides the type `%s` of the initial environment (the name refers to this definition)"
                   n n);
            twice n p;
            let k, body, is_sum = split_type_def rhs in
            if is_sum then begin
              let full = full_name ns.npath n in
              let d = new_decl ~dns:ns.npath full k true in
              d.cnames <- ctor_names c full;
              Hashtbl.replace ns.ntypes n (T_done (D d));
              sums := (ns, d, k, body) :: !sums
            end
            else Hashtbl.replace ns.ntypes n (T_alias { an = k; abody = body; ans = ns; astate = Todo })
          | XEffect (n, k, p) ->
            check_reserved n p;
            twice n p;
            let d = new_decl ~dns:ns.npath (full_name ns.npath n) k false in
            c.effect_decls <- d :: c.effect_decls;
            Hashtbl.replace ns.ntypes n (T_done (D d))
          | _ -> ())
        x.items;
      List.iter
        (function
          | XDef (n, _, p) | XDecl (n, _, p) ->
            if hides_prelude_value c n && not (Hashtbl.mem c.ns_names (ns.npath, n)) then
              warn c p "W0004"
                (sf "the name `%s` hides the name `%s` of the initial environment (the name refers to this definition)"
                   n n);
            Hashtbl.replace c.ns_names (ns.npath, n) ()
          | _ -> ())
        x.items)
    ns_list;
  List.iter
    (fun (ns, (x : xns)) ->
      List.iter
        (function
          | XDeprecated (n, p, desc) ->
            if Hashtbl.mem c.deprecated (ns.npath, n) then err p "E0456" (sf "`%s` is marked `deprecated` twice" n);
            Hashtbl.replace c.deprecated (ns.npath, n) desc
          | _ -> ())
        x.items)
    ns_list;
  List.rev !sums

let rec outer_entry c ns name =
  match ns.nparent with
  | Some p when p != c.root -> (
    match Hashtbl.find_opt p.ndefs name with Some e -> Some e | None -> outer_entry c p name)
  | _ -> prelude_value c name

(* a copy that does not change when the trail is rolled back *)
let rec resolved t =
  match prune t with
  | TFun (a, b, _) -> tfun (resolved a) (resolved b)
  | TApp (a, b, _) -> tapp (resolved a) (resolved b)
  | TExt (a, b, _) -> text (resolved a) (resolved b)
  | TCon (d, args, _) -> tcon d (List.map resolved args)
  | t -> t

(* an implementation must be written in the namespace of its type or of its declaration *)
let check_orphan ns n g itype p =
  let ts =
    Solve.trial (fun () ->
        let a, _, mapping = instantiate 1 g.gscheme in
        ignore (Solve.try_unify (fun () -> unify a (instantiate_ty 1 itype)));
        List.filter_map (fun h -> Option.map resolved (List.assq_opt h mapping)) (hole_vars g))
  and head_ns t = match prune t with TCon (d, _, _) -> d.dns | _ -> None in
  let inside = function Some dn -> is_prefix dn ns.npath | None -> false in
  if not (inside g.gns || List.exists (fun t -> inside (head_ns t)) ts) then begin
    let paren s = if String.contains s ' ' && s.[0] <> '(' && s.[0] <> '[' then "(" ^ s ^ ")" else s in
    err p "E0506"
      (sf
         "orphan implementation: `%s @%s` must be written in the namespace that defines `%s`, or in the one that declares `%s` (or inside them)"
         n
         (String.concat " @" (List.map (fun t -> paren (show t)) ts))
         (String.concat "` or `" (List.map (fun t -> show t) ts))
         n)
  end

(* `compare` of `derive <`: kept only if every concrete field type has a `compare` implementation *)
let drop_conditional c conditional =
  let dropped = ref [] in
  (match prelude_value c "compare" with
   | Some (E_group cg) ->
     let field_ok ft =
       match prune ft with
       | TVar _ -> true
       | _ ->
         Solve.trial (fun () ->
             let a, _, _ = instantiate 1 cg.gscheme in
             match prune a with
             | TFun (p, _, _) -> ( try unify p ft; Solve.matching c cg a <> [] with Unify_fail -> false)
             | _ -> false)
     in
     let changed = ref true in
     while !changed do
       changed := false;
       List.iter
         (fun (inst, target) ->
           if List.memq inst target.insts then begin
             let fields =
               match prune inst.ischeme.sty with
               | TFun (t, _, _) -> (
                 match prune t with
                 | TCon (d, args, _) -> List.concat_map (List.map (fun f -> subst_params f args)) d.ctors
                 | _ -> [])
               | _ -> []
             in
             if not (List.for_all field_ok fields) then begin
               target.insts <- List.filter (fun i -> i != inst) target.insts;
               dropped := inst :: !dropped;
               changed := true
             end
           end)
         conditional
     done
   | _ -> ());
  !dropped

(* ---- stage A: declarations, implementations, annotated and plain definitions of a namespace ---- *)
let collect_items c (ns, (x : xns)) insts conditional : item list =
  c.cur_ns <- Some ns;
  let out = ref [] in
  let emit i = out := i :: !out in
  let anns = Hashtbl.create 16 and defs = Hashtbl.create 16 in
  let ann_order = ref [] in
  List.iter
    (function
      | XAnn (n, ty, p, cons) ->
        if Hashtbl.mem anns n then err p "E0440" (sf "`%s` has two type annotations" n);
        Hashtbl.replace anns n (annotation_scheme c ty, cons);
        ann_order := (n, p) :: !ann_order
      | XDef (n, _, p) ->
        (match Hashtbl.find_opt ns.ndefs n with
         | Some (E_group _) ->
           err p "E0505" (sf "`%s` is declared with a hole, so write its implementations as `%s @Type: ...`" n n)
         | _ -> ());
        if Hashtbl.mem defs n then
          err p "E0453" (sf "in the namespace `%s`, `%s` is defined twice" (dotted ns.npath) n);
        Hashtbl.replace defs n ()
      | _ -> ())
    x.items;
  List.iter
    (fun (n, p) ->
      if not (Hashtbl.mem defs n) then
        err p "E0451"
          (sf
             "`%s` has a type annotation but no binding of its value (write the value as another binding `%s: ...`; a hole like `_a` in the type declares per-type implementations)"
             n n))
    (List.rev !ann_order);
  List.iter
    (function
      | XDecl (n, _, _) -> (
        match Hashtbl.find_opt ns.ndefs n with Some (E_group g) -> emit (I_decl g) | _ -> ())
      | XImpl (n, ty, rhs0, p, _) ->
        let shown, g =
          if String.contains n '.' && not (has_prefix prelude_prefix n) then begin
            let shown = strip_root n in
            match resolve_value_full ~pos:p c n with
            | Some (E_group g, _) -> (shown, base_group g)
            | Some _ -> not_a_group (last_part shown) shown p
            | None -> err p "E0447" (sf "the name `%s` is not defined" shown)
          end
          else
            match Hashtbl.find_opt ns.ndefs n with
            | Some (E_group g) -> (n, base_group g)
            | _ -> (
              match outer_entry c ns n with Some (E_group g) -> (n, base_group g) | _ -> not_a_group n n p)
        in
        let rhs = Expand.nexp c [] rhs0 in
        let itype = Solve.impl_type c g ty p in
        check_orphan ns shown g itype p;
        Solve.overlap_check shown (all_insts g) itype p;
        let inst = new_instance g itype (new_slot c (sf "%s @%s" shown (show itype))) in
        if List.memq rhs0 c.ds.derived_compare then conditional := (inst, g) :: !conditional;
        g.insts <- g.insts @ [ inst ];
        insts := inst :: !insts;
        emit (I_inst { irhs = rhs; ins = ns; inst; iname = shown })
      | XDef (n, rhs, p) ->
        let ann = Hashtbl.find_opt anns n in
        let rhs1 =
          Expand.nexp c []
            (match ann with Some (a, _) when has_inside c a.sty -> Expand.coerce_sites rhs | _ -> rhs)
        in
        if n.[0] <> '#' then warn_hides_entry c n p (outer_entry c ns n);
        let full = full_name ns.npath n in
        let dctor =
          match Hashtbl.find_opt c.ctor_tbl full with
          | Some x when x.tinfo.path = Some ns.npath -> Some (ctor_code c x p)
          | _ -> None
        in
        Hashtbl.replace ns.ndefs n (match ann with Some (a, _) -> E_ann a | None -> E_pending);
        emit
          (I_def
             { dname = n; drhs = rhs1; dpos = (if ann = None then p else E.pos rhs1); dns = ns; dslot = new_slot c full;
               dctor; dann = ann; dgen = List.memq rhs c.ds.generated; gdef = None })
      | _ -> ())
    x.items;
  List.rev !out

let plain_of c d : Solve.plain =
  { pname = d.dname; pfull = full_name d.dns.npath d.dname; prhs = d.drhs; pslot = d.dslot; pctor = d.dctor;
    pset = Hashtbl.replace d.dns.ndefs d.dname; penter = (fun () -> c.cur_ns <- Some d.dns) }

(* ---- the entry: `Eff` is run; otherwise a type with `inspect` is printed ---- *)
let check_entry c defs name epos : result =
  let rec go ns = function
    | [ x ] -> ( match Hashtbl.find_opt ns.ndefs x with Some (E_def g) -> Some g | _ -> None)
    | x :: r -> Option.bind (Hashtbl.find_opt ns.nchildren x) (fun s -> go s r)
    | [] -> None
  in
  let g =
    match go c.root (String.split_on_char '.' name) with
    | Some g -> g
    | None -> err epos "E0458" (sf "the entry `%s` is not defined (write the full name, like `Main.main`)" name)
  in
  let dpos =
    match List.find_opt (fun d -> match d.gdef with Some x -> x == g | None -> false) defs with
    | Some d -> d.dpos
    | None -> epos
  in
  let decl n =
    match Infer.prelude_decl c n with
    | Some d -> d
    | None -> Diag.internal (sf "the prelude type %s is not known" n)
  in
  let d_http = decl "Http" and d_fail = decl "Fail" and d_random = decl "Random" in
  let infer_code slot_name (e : E.e) =
    begin_def c;
    c.cur_ns <- Some c.root;
    let _, code = Infer.infer c e in
    Infer.resolve_apps c;
    ignore (Solve.solve c c.pending (fun _ -> false) None);
    end_def c;
    let slot = new_slot c slot_name in
    set_code c slot code;
    slot
  in
  (* the effects an entry may leave to the host: Io, Http, Fail e (e with inspect) and Random. Gives the failure types
     and whether Random is there *)
  let host_effects row server =
    let labels, tail = row_items row in
    (match prune tail with TVar _ -> ( try unify tail TEmpty with Unify_fail -> ()) | _ -> ());
    let fails = ref [] and random = ref false in
    List.iter
      (fun l ->
        match prune l with
        | TCon (d, _, _) when d == c.d.io || d == d_http -> ()
        | TCon (d, _, _) when d == d_random -> random := true
        | TCon (d, [ e ], _) when d == d_fail -> fails := !fails @ [ e ]
        | _ ->
          let tail = "an entry may leave only `Io`, `Http`, `Fail e` and `Random` (handle the others with `handle`)" in
          if server then
            err dpos "E0572" (sf "the entry `%s` of a server can raise the effect `%s`; %s" name (show l) tail)
          else
            err dpos "E0540" (sf "the entry `%s` can raise the effect `%s`, which is not handled; %s" name (show l) tail))
      labels;
    if prune tail <> TEmpty then
      err dpos "E0541"
        (sf "the effects of the entry `%s` are not known (write its type, like `%s: Io Unit`)" name name);
    (!fails, !random)
  in
  let v n = E.Var ("#prelude." ^ n, epos) in
  let entry_ref = E.Var ("#root." ^ name, epos) in
  (* the entry with what is left of Fail and Random handled: Random with a seed from the system, Fail by ending the run
     with `failed: ` and the inspect form *)
  let left_handled comp fails random lam slot_name =
    let e = if random then E.App (v "Random.with-io", [ comp ], epos) else comp in
    let e = if fails <> [] then E.App (v "#entry-fail", [ e ], epos) else e in
    let e = if lam then E.Lam ([ Var ("_", epos) ], e, epos) else e in
    try infer_code slot_name e
    with Diag.Error { code; _ } when String.starts_with ~prefix:"E046" code && fails <> [] ->
      let ft = String.concat " " (List.map (fun f -> show f) fails) in
      err dpos "E0575"
        (sf
           "the entry `%s` can leave the effect `Fail %s`, but `%s` has no `inspect`, which shows the failure (derive it with `derive inspect`, or handle the failure with `handle`, such as `Fail.catch`)"
           name ft ft)
  in
  let t, _, _ = instantiate 0 g.gsch in
  let is_named t n = match prune t with TCon (d, [], _) -> d == decl n | _ -> false in
  let gives_response t =
    match prune t with
    | TCon (_, (_ :: _ as args), _) -> is_named (snd (split_last args)) "Response"
    | TApp (_, x, _) -> is_named x "Response"
    | _ -> false
  in
  match prune t with
  | TFun (a, b, _) when is_named a "Request" || gives_response b ->
    (* a function entry is the handler of a server, used at `Request -> Eff {..} Response` *)
    let row = fresh_var 1 in
    let want = tfun (tcon (decl "Request") []) (tcon c.d.eff [ row; tcon (decl "Response") [] ]) in
    begin_def c;
    c.cur_ns <- Some c.root;
    let ty, code = Infer.infer c entry_ref in
    (try unify ty want
     with Unify_fail ->
       err epos "E0571"
         (sf
            "the entry `%s` has the type `%s`; the handler of a server has the type `Request -> Eff {..} Response`"
            name (show ty)));
    Infer.resolve_apps c;
    ignore (Solve.solve c c.pending (fun _ -> false) None);
    let fails, random = host_effects row true in
    end_def c;
    let slot =
      if fails = [] && not random then begin
        let s = new_slot c "#server-entry" in
        set_code c s code;
        s
      end
      else left_handled (App (entry_ref, [ Var ("%1", epos) ], epos)) fails random true "#server-entry"
    in
    { entry = Some (slot, epos); inspect_slot = None; server = true }
  | _ -> (
    if g.gsch.cons <> [] then begin
      let names = new_names () in
      ignore (show ~names g.gsch.sty);
      err epos "E0459"
        (sf "type variables remain in the entry `%s`, so implementations cannot be selected (required: %s)" name
           (String.concat ", " (List.map (fun (g, ct) -> g.gname ^ ": " ^ show ~names ct) g.gsch.cons)))
    end;
    match prune t with
    | TCon (d, [ row; _ ], _) when d == c.d.eff ->
      let fails, random = host_effects row false in
      let slot = if fails = [] && not random then g.slot else left_handled entry_ref fails random false "#main-entry" in
      { entry = Some (slot, epos); inspect_slot = None; server = false }
    | _ -> (
      let saved = c.warnings in
      match
        let p : pos = { src = Source.make "<main>" ""; off = 0 } in
        infer_code "#main-inspect" (App (Var ("#prelude.inspect", p), [ Var ("#root." ^ name, p) ], p))
      with
      | slot -> { entry = Some (g.slot, epos); inspect_slot = Some slot; server = false }
      | exception Diag.Error _ ->
        end_def c;
        c.warnings <- saved;
        let rec undecided t1 =
          match prune t1 with
          | TVar _ -> true
          | TCon (_, args, _) -> List.exists undecided args
          | TApp (a, b, _) | TFun (a, b, _) | TExt (a, b, _) -> undecided a || undecided b
          | _ -> false
        in
        let is_fun = match prune t with TFun _ -> true | _ -> false in
        if (not is_fun) && undecided t then
          err epos "E0460"
            (sf
               "the type `%s` of the entry `%s` is not decided, so it cannot be printed (write a type annotation or `@`)"
               (show t) name)
        else
          err epos "E0545"
            (sf "the entry `%s` has the type `%s`, which is neither `Eff {Io} a` nor a type with `inspect`" name
               (show t))))

let check_sources c nss entry need_main : result =
  c.in_prelude <- false;
  reset_has c;
  Expand.build_ctor_tbl c;
  Hashtbl.reset c.ns_names;
  let ns_list = build_namespaces c nss in
  let sums = register_types c ns_list in
  (* ---- declarations first, in every namespace ---- *)
  List.iter
    (fun (ns, (x : xns)) ->
      c.cur_ns <- Some ns;
      List.iter
        (function
          | XDecl (n, ty, p) ->
            if Hashtbl.mem ns.ndefs n then
              err p "E0507" (sf "in the namespace `%s`, `%s` is declared twice" (dotted ns.npath) n);
            let a = Solve.declaration_scheme c ty p in
            (match outer_entry c ns n with
             | Some (E_group g) when alpha_eq (base_group g).gscheme.sty a.sty ->
               err p "E0476" (sf "`%s`, a name with implementations, is already declared with the same type" n)
             | e -> warn_hides_entry c n p e);
            Hashtbl.replace ns.ndefs n
              (E_group
                 { gname = full_name ns.npath n; gscheme = a; gparent = None; gns = Some ns.npath; insts = [] })
          | _ -> ())
        x.items)
    ns_list;
  List.iter (fun (ns, (d : decl), k, body) -> c.cur_ns <- Some ns; d.ctors <- sum_ctors c k body) sums;
  List.iter
    (fun (ns, (x : xns)) ->
      c.cur_ns <- Some ns;
      List.iter
        (function
          | XType (n, _, _) -> (
            match Hashtbl.find_opt ns.ntypes n with
            | Some (T_alias a) -> ignore (force_alias c n a (E.pos a.abody))
            | _ -> ())
          | _ -> ())
        x.items)
    ns_list;
  let user_insts = ref [] and conditional = ref [] in
  let ns_items = List.map (fun x -> (x, collect_items c x user_insts conditional)) ns_list in
  let dropped = drop_conditional c (List.rev !conditional) in
  user_insts := List.filter (fun i -> not (List.memq i dropped)) !user_insts;
  let ns_items =
    List.map
      (fun (x, items) ->
        (x, List.filter (function I_inst i -> not (List.memq i.inst dropped) | _ -> true) items))
      ns_items
  in
  let all_items = List.concat_map snd ns_items in
  let defs = List.filter_map (function I_def d -> Some d | _ -> None) all_items in
  let insts = List.filter_map (function I_inst i -> Some i | _ -> None) all_items in
  let plains, polys = List.partition (fun d -> d.dann = None) defs in
  (* strongly connected components of definitions (dependencies first); names that are not among them are found too, so
     that they hide outer ones *)
  let components ds =
    let arr = Array.of_list ds in
    let index = Hashtbl.create 64 in
    Array.iteri (fun i d -> Hashtbl.replace index (d.dns.npath, d.dname) i) arr;
    let get ns n =
      if Hashtbl.mem c.ns_names (ns.npath, n) then Some (Hashtbl.find_opt index (ns.npath, n)) else None
    in
    let succ =
      Array.map
        (fun d ->
          List.filter_map
            (fun n -> match lookup_name c get d.dns n with Some (_, r, _) -> r | None -> None)
            (Infer.free_names [] d.drhs []))
        arr
    in
    List.map
      (fun comp ->
        let cyclic = match comp with [ j ] -> List.mem j succ.(j) | _ -> true in
        (List.map (Array.get arr) comp, cyclic))
      (Infer.sccs (Array.length arr) (Array.get succ))
  in
  let plain_sccs = List.map fst (components plains) in
  (* ---- stage C: checking with instance selection, until the dictionary arguments stop changing ---- *)
  let signature () =
    let one s =
      let st = new_sig () in
      let r = type_sig st s.sty in
      let cs = List.map (fun (g, ct) -> sf "%s:%d" g.gname (type_sig st ct)) s.cons in
      sf "%s|%d|%s" (Buffer.contents st.sbuf) r (String.concat "," cs)
    in
    List.map (fun d -> match d.gdef with Some g -> one g.gsch | None -> "") (plains @ polys)
    @ List.map (fun i -> one i.ischeme) !user_insts
  in
  let rec rounds k prev =
    List.iter
      (fun group ->
        let gs = Solve.infer_plains c (List.map (plain_of c) group) (List.hd group).dpos in
        List.iter2 (fun d g -> d.gdef <- Some g) group gs)
      plain_sccs;
    List.iter
      (fun d ->
        let ann, declared = Option.get d.dann in
        c.cur_ns <- Some d.dns;
        d.gdef <-
          Some
            (Solve.infer_poly ~poly_rec:true ~declared ?ctor_code:d.dctor c d.dname (full_name d.dns.npath d.dname) ann
               d.drhs d.dslot
               (Hashtbl.replace d.dns.ndefs d.dname)))
      polys;
    List.iter
      (fun i ->
        c.cur_ns <- Some i.ins;
        Solve.infer_instance c i.inst i.irhs (sf "the type of the implementation of `%s` does not match" i.iname))
      insts;
    c.level <- 1;
    List.iter (Solve.finalize_instance c) (List.rev !user_insts);
    c.level <- 0;
    let sg = signature () in
    if sg <> prev && k + 1 <= 30 then rounds (k + 1) sg
  in
  rounds 0 [];
  (* ---- non-function values on a cycle of references ---- *)
  List.iter
    (fun (comp, cyclic) ->
      if cyclic then
        List.iter (fun d -> if not (Infer.self_ref_ok d.drhs) then Infer.self_ref_error d.dpos d.dname) comp)
    (components defs);
  (* ---- records: the check output and the tests ---- *)
  let test_decl = Infer.prelude_decl c "Test" in
  let is_test s =
    s.cons = [] && match prune s.sty with TCon (d, [], _) -> (match test_decl with Some x -> x == d | None -> false) | _ -> false
  in
  c.report <- [];
  c.tests <- [];
  let report n t = c.report <- (n, t) :: c.report in
  List.iter
    (fun ((ns, (x : xns)), items) ->
      List.iter (function XType (n, _, _) -> report (full_name ns.npath n) "Type" | _ -> ()) x.items;
      List.iter
        (function
          | I_def { gdef = Some g; dgen; _ } ->
            if not (String.contains g.name '#') then begin
              if (not dgen) && is_test g.gsch then c.tests <- (g.name, g.slot) :: c.tests;
              report g.name (scheme_text g.gsch)
            end
          | I_def _ -> ()
          | I_inst i -> report i.inst.igroup.gname (scheme_text i.inst.ischeme ^ "   ;; implementation")
          | I_decl g -> report g.gname (scheme_text g.gscheme ^ "   ;; declaration"))
        items)
    ns_items;
  let res =
    match entry with
    | Some (name, epos) -> check_entry c defs name epos
    | None ->
      if need_main then
        Diag.fail Diag.Type "E0457" "there is no entry to run (write `project { entry: Main.main, },`)" None;
      { entry = None; inspect_slot = None; server = false }
  in
  c.cur_ns <- None;
  let key (w : Diag.warn) = (w.wpos.src.name, w.wpos.off, w.wcode, w.wmsg) in
  c.warnings <- List.sort_uniq (fun a b -> compare (key b) (key a)) c.warnings;
  res

(* the program for the compiler *)
let program c (r : result) : Core.program =
  { defs = List.rev_map (fun k -> (k, Hashtbl.find c.codes k)) c.code_order; entry = r.entry; inspect = r.inspect_slot;
    server = r.server }

let warnings c = List.rev c.warnings

(* check the program's namespaces with a checker that has checked the prelude *)
let check_after_prelude c nss entry need_main =
  try program c (check_sources c nss entry need_main)
  with Diag.Error e as ex ->
    e.warnings <- warnings c;
    raise ex
