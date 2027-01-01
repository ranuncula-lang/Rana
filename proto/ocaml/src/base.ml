(* The state of the checker and what every part of it uses: name lookup, type expressions, messages. *)
open Types
module E = Fcore
module SMap = Map.Make (String)

type pos = Source.pos

(* a type scheme: generalized variables are at level `generic`; cons are the implementations it requires *)
type scheme = { sty : ty; mutable cons : (group * ty) list }

(* a name with per-type implementations *)
and group = {
  gname : string; gscheme : scheme; gparent : group option; gns : string list option; mutable insts : instance list;
}

and istate = Pending | Solving | Done

and instance = {
  igroup : group;
  islot : string;
  mutable ischeme : scheme;
  mutable skolems : rigid list;
  mutable gens : tvar list;
  mutable ipending : ph list;
  mutable ibody : Core.t;
  mutable state : istate;
  mutable self_refs : ph list;
  mutable iframe : dict_frame;
}

(* the dictionary arguments of one top-level definition or implementation (local ids made on demand) *)
and dict_frame = { mutable ids : int list (* reversed *) }

(* a use of a name with implementations (or of a definition being checked), resolved later *)
and ph = {
  hole : Core.hole; pgroup : group option; pty : ty; frame : dict_frame; ppos : pos; depth : int;
  mutable is_self : bool;
  mutable packing : (string * ty) option;
}

type bind_frame = { bname : string; bpos : pos; mono : ty; bid : int }

type frame =
  | F_dicts
  | F_lam of ty list * int list
  | F_slam of ty list * int list
  | F_bind of bind_frame
  | F_group of bind_frame list

type gdef = { name : string; slot : string; gsch : scheme }
type self_mono = { stype : ty; mutable refs : ph list }
type tent = { tgroup : group; mutable occ : ph list }

type entry =
  | E_def of gdef
  | E_self of self_mono
  | E_group of group
  | E_tent of tent
  | E_ann of scheme
  | E_pending

type tentry = T_done of tdef | T_alias of alias_def
and alias_state = Todo | Doing | Made of tdef
and alias_def = { an : int; abody : E.e; ans : ns; mutable astate : alias_state }

and ns = {
  npath : string list;
  nparent : ns option;
  ndefs : (string, entry) Hashtbl.t;
  ntypes : (string, tentry) Hashtbl.t;
  nchildren : (string, ns) Hashtbl.t;
}

type var_map = { vlevel : int; mutable vars : (string * ty) list; mutable order : ty list }

(* an application whose head's type may not be known yet (case analysis or a function call) *)
type pending_app = {
  mutable head : ty;
  mutable args : (ty * pos) list;
  result : ty;
  alevel : int;
  apos : pos;
  internal : bool;
  fname : string;  (* "": not known *)
  nargs : int;
  arg_vars : (int * string) list;
  mutable on_match : unit -> unit; (* called when the head turns out to be a sum type value (case analysis) *)
}

(* constructor information (from type definitions; no type checking needed) *)
type ctor_entry = {
  full : string; short : string; tinfo : Desugar.sum_info; index : int; carity : int; cfields : string list option;
}

type decls = {
  num : decl; float : decl; text : decl; typ : decl; array : decl; eff : decl; io : decl; regex : decl; bytes : decl;
  seed : decl; map : decl; set : decl;
}

type t = {
  ds : Desugar.t;
  d : decls;
  mutable effect_decls : decl list;
  mutable level : int;
  mutable scope : frame list;
  local_count : (string, int) Hashtbl.t;
  mutable pending : ph list;
  globals : (string, entry) Hashtbl.t;           (* prelude names *)
  root : ns;
  mutable cur_ns : ns option;                    (* namespace being checked (None for the prelude) *)
  mutable tenv : tdef SMap.t;
  codes : (string, Core.t) Hashtbl.t;            (* the code of each global slot *)
  mutable code_order : string list;              (* reversed *)
  mutable in_prelude : bool;
  mutable warnings : Diag.warn list;             (* reversed *)
  mutable def_vm : var_map;
  mutable cur_dicts : dict_frame;
  mutable id_counter : int;
  mutable slot_counter : int;
  deprecated : (string list * string, string) Hashtbl.t;
  mutable has_info : (decl * group list) list;   (* (has ...) types *)
  mutable has_added : (group * instance) list;
  prim_types : (string, scheme) Hashtbl.t;
  (* inference *)
  mutable pending_apps : pending_app list;
  mutable self_checks : (pos * string * E.e) list;
  mutable dobinds : (ty * ty * Core.hole * Core.t * pos) list;
  mutable coercions : (ty * ty * Core.hole * Core.t * pos * int * bool) list;
  (* expansion *)
  ctor_tbl : (string, ctor_entry) Hashtbl.t;
  ns_names : (string list * string, unit) Hashtbl.t;
  mutable fresh_counter : int;
  mutable back_max : int;
  mutable back_name : string;
  mutable pat_steps : int;
  ctor_infos : (string, Value.ctor) Hashtbl.t;
  (* what tools read: names and their types in written order, and the slots of definitions of type Test (reversed) *)
  mutable report : (string * string) list;
  mutable tests : (string * string) list;
}

(* what a reference refers to: a binding inside an expression (its place), a name of a namespace, a name of the prelude *)
type target = To_local of pos | To_global of string | To_prelude

(* What `rana lsp` reads: the names in the user's sources and their types, collected while `on` is set. They are there
   after an error too, as far as the check got. The lists are reversed. *)
module Record = struct
  let on = ref false
  let refs : (pos * string * target * ty) list ref = ref []
  let locals : (pos * string * ty) list ref = ref []
  let defs : (string * pos) list ref = ref []
  let checker : t option ref = ref None

  let clear () = refs := []; locals := []; defs := []; checker := None
  let active c = !on && not c.in_prelude
  let reference c p name target t = if active c then refs := (p, name, target, t) :: !refs
  let local c p name t = if active c && name <> "" && name.[0] <> '#' then locals := (p, name, t) :: !locals
  let def c full p = if active c then defs := (full, p) :: !defs
end

let sf = Printf.sprintf
let max_depth = 64
let io_row c = text (tcon c.d.io []) TEmpty
let new_vm vlevel = { vlevel; vars = []; order = [] }
let new_frame () = { ids = [] }

let new_ns npath nparent =
  { npath; nparent; ndefs = Hashtbl.create 32; ntypes = Hashtbl.create 8; nchildren = Hashtbl.create 8 }

let create ds =
  let b name k = new_decl name k false in
  let d =
    { num = b "Num" 0; float = b "Float" 0; text = b "Text" 0; typ = b "Type" 0; array = b "Array" 1; eff = b "Eff" 2;
      io = b "Io" 0; regex = b "Regex" 0; bytes = b "Bytes" 0; seed = b "Seed" 0; map = b "Map" 2; set = b "Set" 1 }
  in
  let tenv =
    List.fold_left
      (fun m (x : decl) -> SMap.add x.dname (D x) m)
      SMap.empty
      [ d.num; d.float; d.text; d.bytes; d.typ; d.array; d.eff; d.regex; d.seed; d.map; d.set ]
  in
  let io = Alias (1, tcon d.eff [ text (tcon d.io []) TEmpty; TParam 0 ]) in
  { ds; d; effect_decls = [ d.io ]; level = 0; scope = []; local_count = Hashtbl.create 64; pending = [];
    globals = Hashtbl.create 1024; root = new_ns [] None; cur_ns = None; tenv = SMap.add "Io" io tenv;
    codes = Hashtbl.create 2048; code_order = []; in_prelude = true; warnings = []; def_vm = new_vm 1;
    cur_dicts = new_frame (); id_counter = 0; slot_counter = 0; deprecated = Hashtbl.create 8; has_info = [];
    has_added = []; prim_types = Hashtbl.create 256; pending_apps = []; self_checks = []; dobinds = []; coercions = [];
    ctor_tbl = Hashtbl.create 128; ns_names = Hashtbl.create 256; fresh_counter = 0; back_max = 0; back_name = "";
    pat_steps = 0; ctor_infos = Hashtbl.create 128; report = []; tests = [] }

let is_effect c d = List.memq d c.effect_decls
let is_eff_type c t = match prune t with TCon (d, _, _) -> d == c.d.eff | _ -> false
let fresh_id c = c.id_counter <- c.id_counter + 1; c.id_counter

let dict_id c (f : dict_frame) i =
  while List.length f.ids <= i do f.ids <- fresh_id c :: f.ids done;
  List.nth f.ids (List.length f.ids - 1 - i)

let set_code c slot code = Hashtbl.replace c.codes slot code

(* a new global slot; the key is unique *)
let new_slot c name =
  let add k = set_code c k Core.Unset; c.code_order <- k :: c.code_order; k in
  if not (Hashtbl.mem c.codes name) then add name
  else begin
    c.slot_counter <- c.slot_counter + 1;
    add (sf "%s#%d" name c.slot_counter)
  end

let warn c p code msg = if not c.in_prelude then c.warnings <- Diag.warn p code msg :: c.warnings
let err = Diag.type_err

(* ---- frames ---- *)
let push_frame c f = c.scope <- f :: c.scope
let pop_frame c = c.scope <- List.tl c.scope
let frame_names = function F_bind b -> [ b.bname ] | F_group l -> List.map (fun b -> b.bname) l | _ -> []

let count_names c f =
  List.iter
    (fun n ->
      Hashtbl.replace c.local_count n (1 + Option.value (Hashtbl.find_opt c.local_count n) ~default:0))
    (frame_names f)

let push_bind_frame c f = count_names c f; push_frame c f

let pop_bind_frame c =
  List.iter
    (fun n ->
      match Hashtbl.find_opt c.local_count n with
      | Some k when k > 1 -> Hashtbl.replace c.local_count n (k - 1)
      | _ -> Hashtbl.remove c.local_count n)
    (frame_names (List.hd c.scope));
  pop_frame c

let reset_scope c l =
  c.scope <- l;
  Hashtbl.reset c.local_count;
  List.iter (count_names c) l

let locally_bound c name = Hashtbl.mem c.local_count name

(* ---- names ---- *)
let prelude_prefix = "#prelude."
let root_prefix = "#root."
let has_prefix pre s = String.length s > String.length pre && String.starts_with ~prefix:pre s
let drop_prefix pre s = String.sub s (String.length pre) (String.length s - String.length pre)
let dotted = String.concat "."
let full_name path n = dotted (path @ [ n ])

let rec is_prefix pre l =
  match (pre, l) with [], _ -> true | a :: p, b :: r -> a = b && is_prefix p r | _ -> false

let last_part n =
  match String.rindex_opt n '.' with None -> n | Some k -> String.sub n (k + 1) (String.length n - k - 1)

let before_last_dot n = match String.rindex_opt n '.' with None -> "" | Some k -> String.sub n 0 k
let strip_root n = if has_prefix root_prefix n then drop_prefix root_prefix n else n
let strip_prelude n = if has_prefix prelude_prefix n then drop_prefix prelude_prefix n else n
let shown_name n = if has_prefix root_prefix n then strip_root n else strip_prelude n
let starts_us n = n <> "" && n.[0] = '_'

let rec lookup_chain get ns name =
  match get ns name with
  | Some e -> Some (ns, e)
  | None -> ( match ns.nparent with Some p -> lookup_chain get p name | None -> None)

let descend get start segs =
  let rec go ns = function
    | s :: (_ :: _ as rest) when Hashtbl.mem ns.nchildren s -> go (Hashtbl.find ns.nchildren s) rest
    | [ n ] when ns != start -> Option.map (fun e -> (ns, e)) (get ns n)
    | _ -> None
  in
  go start segs

let rec ns_owner cur first =
  if Hashtbl.mem cur.nchildren first then Some cur
  else match cur.nparent with Some p -> ns_owner p first | None -> None

(* the namespace, the entry, and whether the name was qualified *)
let lookup_raw c get cur name =
  let q r = Option.map (fun (f, e) -> (f, e, true)) r in
  if has_prefix root_prefix name then
    q (descend get c.root (String.split_on_char '.' (drop_prefix root_prefix name)))
  else if String.contains name '.' then begin
    let segs = String.split_on_char '.' name in
    match ns_owner cur (List.hd segs) with None -> None | Some owner -> q (descend get owner segs)
  end
  else
    match lookup_chain get cur name with
    | Some (ns, e) when ns != c.root -> Some (ns, e, false)
    | _ -> None

let private_error name (found : ns) p =
  err p "E0445"
    (sf
       "`%s` is a private name (it starts with `_`) and cannot be referenced from outside the namespace `%s`"
       (strip_root name) (dotted found.npath))

let lookup_name ?pos c get cur name =
  let r = lookup_raw c get cur name in
  (match (r, pos) with
   | Some (f, _, q), Some p ->
     let last = last_part name in
     let outside = not (is_prefix f.npath cur.npath) in
     (match Hashtbl.find_opt c.deprecated (f.npath, last) with
      | Some desc when outside ->
        c.warnings <- Diag.warn p "W0001" (sf "%s is deprecated. %s" (full_name f.npath last) desc) :: c.warnings
      | _ -> ());
     if q && starts_us last && outside then private_error name f p
   | _ -> ());
  r

let prelude_value c name = Hashtbl.find_opt c.globals name

(* a user namespace hides an initial-environment namespace of the same name *)
let hidden_initial c name =
  match (String.index_opt name '.', c.cur_ns) with
  | Some k, Some cur -> ns_owner cur (String.sub name 0 k) <> None
  | _ -> false

(* value names: namespaces from inside out, dotted names, then the initial environment *)
let resolve_value_full ?pos c name =
  match c.cur_ns with
  | None -> Option.map (fun e -> (e, None)) (Hashtbl.find_opt c.globals name)
  | Some cur -> (
    match lookup_name ?pos c (fun ns n -> Hashtbl.find_opt ns.ndefs n) cur name with
    | Some (f, e, q) -> Some (e, Some (f, q))
    | None ->
      if has_prefix root_prefix name || hidden_initial c name then None
      else Option.map (fun e -> (e, None)) (prelude_value c name))

let resolve_value c name = Option.map fst (resolve_value_full c name)

let rec all_insts g =
  match g.gparent with
  | None -> g.insts
  | Some p ->
    g.insts
    @ List.filter
        (fun i -> not (List.exists (fun o -> alpha_eq o.ischeme.sty i.ischeme.sty) g.insts))
        (all_insts p)

let base_group g = Option.value g.gparent ~default:g

let warn_hides_entry c name p e =
  match e with
  | Some (E_group g) when all_insts g <> [] ->
    warn c p "W0002"
      (sf
         "the new binding of `%s` hides `%s`, a name with implementations (the implementations of the original name are unchanged)"
         name name)
  | _ -> ()

let warn_hides c name p = warn_hides_entry c name p (resolve_value c name)

let is_type_name n =
  let l = String.length n in
  let upper ch = ch >= 'A' && ch <= 'Z' in
  let upper_at k = k < l && (upper n.[k] || (n.[k] = '_' && k + 1 < l && upper n.[k + 1])) in
  n = "->" || upper_at 0 || match String.rindex_opt n '.' with Some k -> upper_at (k + 1) | None -> false

let is_hole_var v = String.length v.hint > 1 && v.hint.[0] = '_'
let digits s = s <> "" && Lexer.string_forall Numlit.is_dec s

let pct_digits n =
  if String.length n > 1 && n.[0] = '%' then
    let d = String.sub n 1 (String.length n - 1) in
    if digits d then Some d else None
  else None

let pct_index n =
  match pct_digits n with
  | Some d when d.[0] <> '0' -> Some (if String.length d > 8 then max_int else int_of_string d)
  | _ -> None

let check_pct name p =
  match pct_digits name with
  | Some d when d.[0] = '0' ->
    err p "E0401" (sf "`%s`: `%%` must be followed by a decimal number without a leading 0" name)
  | _ -> ()

(* ---- messages ---- *)
let edit_distance ?(swaps = true) a b =
  let a = Cp.array a and b = Cp.array b in
  let la = Array.length a and lb = Array.length b in
  let d = Array.make_matrix (la + 1) (lb + 1) 0 in
  for i = 0 to la do d.(i).(0) <- i done;
  for j = 0 to lb do d.(0).(j) <- j done;
  for i = 1 to la do
    for j = 1 to lb do
      let c = if a.(i - 1) = b.(j - 1) then 0 else 1 in
      d.(i).(j) <- min (min (d.(i - 1).(j) + 1) (d.(i).(j - 1) + 1)) (d.(i - 1).(j - 1) + c);
      if swaps && i > 1 && j > 1 && a.(i - 1) = b.(j - 2) && a.(i - 2) = b.(j - 1) then
        d.(i).(j) <- min d.(i).(j) (d.(i - 2).(j - 2) + 1)
    done
  done;
  d.(la).(lb)

let similar_name c n =
  let cands = Hashtbl.create 512 in
  let add x = if x <> "" && (not (String.contains x '#')) && x <> n then Hashtbl.replace cands x () in
  Hashtbl.iter (fun k _ -> add k) c.globals;
  List.iter (fun (k, _, _, _) -> add k) Prim_sigs.list;
  let rec walk ns =
    Hashtbl.iter (fun k _ -> if not (starts_us k) then add (full_name ns.npath k)) ns.ndefs;
    Hashtbl.iter (fun _ s -> walk s) ns.nchildren
  in
  walk c.root;
  let rec up = function None -> () | Some ns -> Hashtbl.iter (fun k _ -> add k) ns.ndefs; up ns.nparent in
  up c.cur_ns;
  let limit = if Cp.length (last_part n) <= 4 then 1 else 2 in
  let word x =
    x <> "" && match x.[0] with 'a' .. 'z' | 'A' .. 'Z' | '_' -> true | _ -> false
  in
  let nns = before_last_dot n in
  let same_ns = nns <> "" && Hashtbl.fold (fun x () acc -> acc || before_last_dot x = nns) cands false in
  if Cp.length n < 3 || not (word n) then None
  else
    Hashtbl.fold
      (fun x () best ->
        if abs (Cp.length x - Cp.length n) > limit || (not (word x)) || hidden_initial c x
           || (same_ns && before_last_dot x <> nns)
        then best
        else begin
          let d = edit_distance n x in
          let key = (d, not (has_prefix n x), x) in
          if d <= limit && match best with Some k -> compare key k < 0 | None -> true then Some key else best
        end)
      cands None
    |> Option.map (fun (_, _, x) -> x)

let removed_name n =
  let use x = Some (sf "use `%s`" x) in
  let ops =
    [ ("add", "+"); ("sub", "-"); ("mul", "*"); ("div", "/"); ("mod", "mod"); ("pow", "^"); ("neg", "~"); ("eq?", "=");
      ("lt?", "<"); ("gt?", ">"); ("le?", "<="); ("ge?", ">=") ]
  in
  let ns = before_last_dot n and base = last_part n in
  match n with
  | "List.filter" | "Array.filter" | "Set.filter" -> use "filter"
  | "Map.filter" ->
    Some "use `filter`, which keeps the pairs whose values satisfy the predicate, or `Map.filter-with-key`"
  | "List.length" | "Array.length" | "Text.length" | "Set.size" | "Map.size" | "Bytes.length" -> use "length"
  | "Array.to-list" | "Set.to-list" -> use "to-list"
  | "Map.values" -> Some "use `to-list`, which gives the values in the order of the keys"
  | "Text.chars" -> use "Text.graphemes"
  | "List.concat-map" -> Some "use `then`, or `flatten (map f xs)`"
  | "Array.concat-map" -> Some "use `flatten (map f xs)`"
  | "List.concat" | "Array.concat" | "Maybe.flatten" | "Result.flatten" -> use "flatten"
  | "List.append" | "Array.append" | "Text.concat" | "Bytes.concat" -> use "cat"
  | "List.empty?" | "Array.empty?" | "Text.empty?" -> use "empty?"
  | "List.reverse" | "Array.reverse" | "Text.reverse" -> use "reverse"
  | "List.of" -> Some "a list is already a list: use it as it is"
  | "Maybe.get-or" | "Result.get-or" -> use "get-or"
  | "Io.all" -> use "collect"
  | "Io.seed" -> Some "random numbers are the effect `Random`: use `Random.with-io` or `Random.with-seed`"
  | "Num.to-text" | "Float.to-text" -> use "display"
  | "inf" -> use "Float.inf"
  | "-inf" -> use "~ Float.inf"
  | "nan" -> use "Float.nan"
  | "List.has?" | "Array.has?" | "Set.has?" -> use (ns ^ ".contains?")
  | "Map.has?" -> use "Map.contains-key?"
  | "List.map-index" | "Array.map-index" -> use (ns ^ ".map-with-index")
  | "Map.to-list" -> use "Map.to-pairs"
  | "Pair.fst" -> use "Pair.first"
  | "Pair.snd" -> use "Pair.second"
  | "Bytes.to-list" -> use "Bytes.to-nums"
  | _ when (ns = "Num" || ns = "Float") && List.mem_assoc base ops -> use (List.assoc base ops)
  | _
    when (ns = "Num" || ns = "Float" || ns = "Text")
         && List.mem base [ "eq?"; "lt?"; "gt?"; "le?"; "ge?"; "eq"; "lt"; "gt"; "le"; "ge" ] ->
    use (List.assoc (if String.ends_with ~suffix:"?" base then base else base ^ "?") ops)
  | _ -> None

let foreign_hint = function
  | "let" | "var" | "val" | "const" -> Some "to bind a name, use a block: `{ x: 1, + x x, }`"
  | "fn" | "fun" | "func" | "function" | "lambda" | "def" -> Some "write a function as `\\x. body`"
  | "return" -> Some "the value of a function is its body; there is no `return`"
  | "then" | "else" -> Some "to choose between two values, write `case condition | True -> a | False -> b`"
  | "true" | "false" -> Some "the values of Bool are `True` and `False`"
  | "null" | "nil" | "none" | "undefined" -> Some "an optional value is a `Maybe`: `Some x` or `None`"
  | "print" | "println" | "puts" | "printf" -> Some "print with `Io.print`, in an entry of type `Eff {Io} a`"
  | _ -> None

let show2 a b =
  let names = new_names () in
  let a = show ~names a in
  let b = show ~names b in
  (a, b)

let unify_at a b p what =
  try unify a b
  with Unify_fail -> let sa, sb = show2 a b in err p "E0402" (sf "%s: `%s` and `%s` do not match" what sa sb)

let flow_at expected actual p what =
  try unify_flow expected actual
  with Unify_fail ->
    let se, sa = show2 expected actual in
    let hint =
      match (prune expected, prune actual) with
      | TCon (d, _, _), TFun _ when d.is_sum ->
        " (a function value becomes a sum type value only when checked against a sum type annotation)"
      | TFun _, TCon (d, _, _) when d.is_sum ->
        " (sum types and function types are different; a sum type value can be matched only at the head of a function application)"
      | _ -> ""
    in
    err p "E0403" (sf "%s: where `%s` is expected, a value of type `%s` cannot be used%s" what se sa hint)

let check_at expected actual p what =
  try unify_check expected actual
  with Unify_fail ->
    let se, sa = show2 expected actual in
    let rec returns_sum t =
      match prune t with TFun (_, b, _) -> returns_sum b | TCon (d, _, _) -> d.is_sum | _ -> false
    in
    let hint =
      if returns_sum expected then
        " (a sum type value definition must return the result type r of the arm call as is)"
      else ""
    in
    err p "E0404" (sf "%s: the annotation `%s` and the definition `%s` do not match%s" what se sa hint)

let new_ph ?(depth = 0) pgroup pty ppos frame =
  { hole = Core.new_hole (); pgroup; pty; frame; ppos; depth; is_self = false; packing = None }

let add_ph c group t p =
  let ph = new_ph (Some group) t p c.cur_dicts in
  c.pending <- ph :: c.pending;
  ph

let begin_def c =
  c.cur_dicts <- new_frame ();
  reset_scope c [ F_dicts ];
  c.level <- 1;
  c.pending <- [];
  c.pending_apps <- [];
  c.def_vm <- new_vm 1

let end_def c =
  clear_trail ();
  reset_scope c [];
  c.level <- 0;
  c.pending <- []

(* the type, its constraints, and the type variable made for each generalized one *)
let instantiate lvl sch =
  let mapping = ref [] in
  let f = function
    | TVar v when v.level = generic -> (
      match List.assq_opt v !mapping with
      | Some n -> Some n
      | None ->
        let n = fresh_var ~hint:v.hint lvl in
        mapping := (v, n) :: !mapping;
        Some n)
    | _ -> None
  in
  let ty = copy_type f sch.sty in
  let cons = List.map (fun (g, ct) -> (g, copy_type f ct)) sch.cons in
  (ty, cons, List.rev !mapping)

let instantiate_ty lvl sty = let t, _, _ = instantiate lvl { sty; cons = [] } in t

(* a computation with fewer effects can be used where more are allowed: closed rows at positive positions get a tail *)
let open_rows c t =
  let rec go pos t1 =
    match prune t1 with
    | TFun (a, b, _) as t ->
      let a1 = go (not pos) a in
      let b1 = go pos b in
      if a1 == a && b1 == b then t else tfun a1 b1
    | TCon (d, [ row; a ], _) when d == c.d.eff ->
      let row = if pos then open_row row else row in
      tcon d [ row; go pos a ]
    | t -> t
  and open_row r =
    match prune r with
    | TExt (l, rest, _) -> text l (open_row rest)
    | TEmpty -> fresh_var ~hint:"r" c.level
    | t -> t
  in
  go true t

(* the inverse of open_rows at generalization: a row tail that occurs once, where open_rows opens it, is closed *)
let close_rows c ts =
  let count = Hashtbl.create 16 in
  let seen = Hashtbl.create 16 and many_seen = Hashtbl.create 16 in
  let mark tbl i = Hashtbl.mem tbl i || (Hashtbl.replace tbl i (); false) in
  let rec many t1 =
    match prune t1 with
    | TVar v -> Hashtbl.replace count v.vid 2
    | t -> let i = node_id t in if i = 0 || not (mark many_seen i) then iter_children many t
  in
  let rec cnt t1 =
    match prune t1 with
    | TVar v -> Hashtbl.replace count v.vid (1 + Option.value (Hashtbl.find_opt count v.vid) ~default:0)
    | t -> let i = node_id t in if i <> 0 && mark seen i then many t else iter_children cnt t
  in
  List.iter cnt ts;
  let rec go pos t1 =
    match prune t1 with
    | TFun (a, b, _) -> go (not pos) a; go pos b
    | TCon (d, [ row; a ], _) when d == c.d.eff ->
      (if pos then
         match row_tail row with
         | TVar v when v.level > 0 && v.level <> generic && Hashtbl.find_opt count v.vid = Some 1 -> v.link <- TEmpty
         | _ -> ());
      go pos a
    | _ -> ()
  in
  List.iter (go true) ts

let replace_rigids pairs t =
  copy_type (function TRigid r -> Option.map (fun v -> TVar v) (List.assq_opt r pairs) | _ -> None) t

(* ---- type expressions ---- *)
let vm_get vm name =
  let add v = vm.order <- v :: vm.order; v in
  if name = "_" then add (fresh_var vm.vlevel)
  else
    match List.assoc_opt name vm.vars with
    | Some v -> v
    | None ->
      let v = fresh_var ~hint:name vm.vlevel in
      vm.vars <- (name, v) :: vm.vars;
      add v

let gen_vars_of t0 =
  let seen = ref [] in
  let m = new_memo () in
  let rec go t1 =
    match prune t1 with
    | TVar v when v.level = generic -> if not (List.memq v !seen) then seen := v :: !seen
    | (TFun _ | TCon _ | TApp _) as t -> if not (visited m (node_id t)) then iter_children go t
    | _ -> ()
  in
  go t0;
  List.rev !seen

let hole_vars g = List.filter is_hole_var (gen_vars_of g.gscheme.sty)

(* ---- (has name...) ---- *)
let has_groups c d = List.assq_opt d c.has_info

let has_inside c t0 =
  c.has_info <> []
  &&
  let seen = new_memo () in
  let rec go t1 =
    match prune t1 with
    | TCon (d, [], _) -> List.mem_assq d c.has_info
    | t when visited seen (node_id t) -> false
    | TFun (a, b, _) | TApp (a, b, _) | TExt (a, b, _) -> go a || go b
    | TCon (_, args, _) -> List.exists go args
    | _ -> false
  in
  go t0

let reset_has c =
  List.iter (fun (g, i) -> g.insts <- List.filter (fun x -> x != i) g.insts) c.has_added;
  c.has_added <- [];
  c.has_info <- []

let rec fun_params t = match prune t with TFun (a, b, _) -> let ps, r = fun_params b in (a :: ps, r) | r -> ([], r)

(* the argument position k (of n) where the hole of g's declaration is the whole argument and nowhere else *)
let has_position g =
  match hole_vars g with
  | [ h ] -> (
    let ps, r = fun_params g.gscheme.sty in
    let occurs t = List.memq h (free_vars t) in
    let direct =
      List.filter_map Fun.id
        (List.mapi (fun i p -> match prune p with TVar v when v == h -> Some i | _ -> None) ps)
    in
    match direct with
    | [ k ] when (not (occurs r)) && List.for_all Fun.id (List.mapi (fun i p -> i = k || not (occurs p)) ps) ->
      Some (h, k, List.length ps)
    | _ -> None)
  | _ -> None

let new_instance group itype slot =
  { igroup = group; islot = slot; ischeme = { sty = itype; cons = [] }; skolems = []; gens = gen_vars_of itype;
    ipending = []; ibody = Core.Unset; state = Done; self_refs = []; iframe = new_frame () }

let has_type c named p =
  let gs =
    List.sort_uniq (fun a b -> compare a.gname b.gname) (List.map (fun (g, _, _) -> g) named)
  in
  match
    List.find_opt (fun (_, gs1) -> List.compare_lengths gs1 gs = 0 && List.for_all2 ( == ) gs1 gs) c.has_info
  with
  | Some (d, _) -> tcon d []
  | None ->
    let d = new_decl (sf "(has %s)" (String.concat " " (List.map (fun g -> g.gname) gs))) 0 false in
    c.has_info <- c.has_info @ [ (d, gs) ];
    let self = tcon d [] in
    List.iteri
      (fun i g ->
        match has_position g with
        | None -> ()
        | Some (h, k, n) ->
          let itype = copy_type (function TVar v when v == h -> Some self | _ -> None) g.gscheme.sty in
          let slot = new_slot c (g.gname ^ " @" ^ d.dname) in
          let ids = List.init n (fun _ -> fresh_id c) in
          let get j id = Core.App (Prim (sf "#has-get:%d" j, p), [ Local (id, p) ], p) in
          let args = List.mapi (fun j id -> if j = k then get 0 id else Core.Local (id, p)) ids in
          set_code c slot (Core.Lam (ids, App (get (i + 1) (List.nth ids k), args, p)));
          let inst = new_instance g itype slot in
          g.insts <- g.insts @ [ inst ];
          c.has_added <- (g, inst) :: c.has_added)
      gs;
    self

let group_named c n =
  match if c.cur_ns = None then Hashtbl.find_opt c.globals n else resolve_value c n with
  | Some (E_group g) -> Some (base_group g)
  | _ -> None

let has_names c items =
  let seen = ref [] in
  List.map
    (fun it ->
      let n, np =
        match it with
        | E.Var (n, np) -> (n, np)
        | e -> err (E.pos e) "E0555" "write names after `has`, such as `(has inspect display)`"
      in
      let shown = shown_name n in
      let g =
        match group_named c n with
        | Some g -> g
        | None ->
          err np "E0556" (sf "`(has %s)`: `%s` is not a name with per-type implementations" shown shown)
      in
      if List.mem g.gname !seen then err np "E0557" (sf "`%s` is written twice in `(has ...)`" shown);
      seen := g.gname :: !seen;
      if List.length (hole_vars g) > 1 then
        err np "E0567"
          (sf "`%s` cannot be listed in `(has ...)`: its declaration `%s` has two or more kinds of holes (A58)" shown
             (show g.gscheme.sty));
      if has_position g = None then
        err np "E0558"
          (sf
             "`%s` cannot be listed in `(has ...)`: the hole of its declaration `%s` must be one whole argument, and must not be in the result or another argument"
             shown (show g.gscheme.sty));
      (g, shown, np))
    items

let rec resolve_type c name p =
  if has_prefix prelude_prefix name then SMap.find_opt (drop_prefix prelude_prefix name) c.tenv
  else
    match c.cur_ns with
    | None -> SMap.find_opt name c.tenv
    | Some cur -> (
      match lookup_name ~pos:p c (fun ns n -> Hashtbl.find_opt ns.ntypes n) cur name with
      | Some (_, T_done d, _) -> Some d
      | Some (_, T_alias a, _) -> Some (force_alias c name a p)
      | None -> if has_prefix root_prefix name then None else SMap.find_opt name c.tenv)

and force_alias c name a p =
  match a.astate with
  | Made d -> d
  | Doing -> err p "E0405" (sf "the alias `%s` contains itself; define recursive types with `Sum`" name)
  | Todo ->
    a.astate <- Doing;
    let saved = c.cur_ns in
    c.cur_ns <- Some a.ans;
    let t = Fun.protect ~finally:(fun () -> c.cur_ns <- saved) (fun () -> conv_type ~nparams:a.an c None a.abody) in
    let d = Alias (a.an, t) in
    a.astate <- Made d;
    d

and closest_type c name =
  let short = last_part name in
  let low = String.lowercase_ascii in
  let best = ref None in
  let see n _ =
    if n <> "" && n.[0] <> '#' then begin
      let d = edit_distance ~swaps:false (low short) (low n) in
      match !best with Some k when compare k (d, n) <= 0 -> () | _ -> best := Some (d, n)
    end
  in
  SMap.iter see c.tenv;
  let rec up = function None -> () | Some ns -> Hashtbl.iter see ns.ntypes; up ns.nparent in
  up c.cur_ns;
  match !best with
  | Some (d, n) when d <= max 1 (Cp.length short / 3) && n <> short -> sf " (did you mean `%s`?)" n
  | _ -> ""

and type_app ?(partial = false) c name args p =
  let n = List.length args in
  match resolve_type c name p with
  | None -> err p "E0406" (sf "the type `%s` is not defined%s" (strip_root name) (closest_type c name))
  | Some (D d) ->
    if is_effect c d then
      err p "E0532"
        (sf "`%s` is an effect, not a type (write it in the effect row of `Eff`, like `Eff {%s} a`)" d.dname d.dname);
    if d.arity <> n && not (partial && n < d.arity) then
      err p "E0407" (sf "the type `%s` takes %d arguments (%d given)" d.dname d.arity n);
    (if d == c.d.eff then
       match args with
       | r :: _ -> (
         match prune r with
         | TExt _ | TEmpty | TVar _ | TRigid _ -> ()
         | _ -> err p "E0533" "the first argument of `Eff` is an effect row, like `{Io}` or `{(Fail e) ..r}`")
       | [] -> ());
    tcon d args
  | Some (Alias (k, tmpl)) ->
    if k <> n then err p "E0407" (sf "the type `%s` takes %d arguments (%d given)" name k n);
    subst_params tmpl args

and conv_type ?nparams ?(partial = false) c vm e : ty =
  let conv x = conv_type ?nparams c vm x in
  let need_arrow p = err p "E0411" "`->` needs an argument type and a return type" in
  let not_written name p = err p "E0438" (sf "`%s` is not a type that can be written" name) in
  let no_var name p = err p "E0412" (sf "the type variable `%s` cannot be used here" name) in
  match e with
  | E.App (Var ("#ann", _), [ t ], _) -> conv_type ?nparams ~partial c vm t
  | E.Var (name, p) -> (
    match pct_index name with
    | Some k -> (
      match nparams with
      | None -> err p "E0430" "a type parameter cannot be used here"
      | Some n ->
        if k < 1 || k > n then err p "E0409" (sf "there is no argument for `%s`" name);
        TParam (k - 1))
    | None -> (
      if name = "Sum" || name = "Fields" then not_written name p;
      if name = "->" then need_arrow p;
      if is_type_name name then type_app ~partial c name [] p
      else match vm with None -> no_var name p | Some vm -> vm_get vm name))
  | E.App (Var ("#has", _), items, p) -> has_type c (has_names c items) p
  | E.App (Var ("#row", _), items, p) ->
    let items, tl = split_last items in
    let tail = match tl with E.Var ("#closed", _) -> TEmpty | t -> conv t in
    let labels =
      List.map
        (fun item ->
          let name, args, ip =
            match item with
            | E.Var (n, p1) -> (n, [], p1)
            | E.App (Var (n, p1), a, _) -> (n, a, p1)
            | e -> err (E.pos e) "E0534" "write an effect name in an effect row"
          in
          let d =
            match resolve_type c name ip with
            | Some (D d) when is_effect c d -> d
            | Some (Alias _) when name = "Io" || name = "#prelude.Io" -> c.d.io
            | Some _ ->
              err ip "E0535"
                (sf "`%s` is a type, not an effect (an effect row holds effects such as `Io` and `Fail e`)" name)
            | None -> err ip "E0536" (sf "the effect `%s` is not defined" name)
          in
          if List.length args <> d.arity then
            err ip "E0537" (sf "the effect `%s` takes %d arguments (%d given)" name d.arity (List.length args));
          (d, tcon d (List.map conv args)))
        items
    in
    let rec dup = function
      | (d, _) :: rest -> if List.mem_assq d rest then Some d else dup rest
      | [] -> None
    in
    (match dup labels with
     | Some d -> err p "E0538" (sf "the effect `%s` appears twice in an effect row" d.dname)
     | None -> ());
    List.fold_right (fun (_, l) acc -> text l acc) labels tail
  | E.App (Var ("->", _), args, p) ->
    if List.length args < 2 then need_arrow p;
    let ps, r = split_last (List.map conv args) in
    fun_chain ps r
  | E.App (Var ((("Sum" | "Fields") as name), _), _, p) -> not_written name p
  | E.App (Var (name, _), args, p) when is_type_name name -> type_app ~partial c name (List.map conv args) p
  | E.App (Var (name, vp), args, _) when pct_index name = None -> (
    match vm with
    | None -> no_var name vp
    | Some vm1 -> List.fold_left (fun f a -> tapp f (conv a)) (vm_get vm1 name) args)
  | e -> err (E.pos e) "E0413" "invalid type expression"

let annotation_scheme c e = { sty = conv_type c (Some (new_vm generic)) e; cons = [] }
let reserved_types = [ "Type"; "Num"; "Float"; "Text"; "Bytes"; "Array"; "Io"; "->"; "Sum"; "Fields" ]

let check_reserved name p =
  if List.mem name reserved_types then
    err p "E0415" (sf "`%s` is a core type of the language and cannot be defined" name)

let hides_prelude_value c n =
  n <> "" && n.[0] <> '#' && match Hashtbl.find_opt c.globals n with Some (E_group _) | None -> false | Some _ -> true

let hides_prelude_type c n = SMap.mem n c.tenv && not (List.mem n reserved_types)

(* the parts of a type definition: the number of parameters, and the constructors when it is a sum *)
let split_type_def rhs =
  let n, body = match rhs with E.Lam (ps, b, _) -> (List.length ps, b) | _ -> (0, rhs) in
  let is_sum = match body with E.App (Var ("Sum", _), _, _) | E.Var ("Sum", _) -> true | _ -> false in
  (n, body, is_sum)

let sum_ctors c n body =
  let cs = match body with E.App (_, args, _) -> args | _ -> [] in
  List.map
    (function
      | E.Var ("Fields", _) -> []
      | E.App (Var ("Fields", _), fs, _) -> List.map (conv_type ~nparams:n c None) fs
      | x -> err (E.pos x) "E0418" "write the arguments of `Sum` as `(Fields ...)`")
    cs

let ctor_names c full =
  match Hashtbl.find_opt c.ds.sum_table full with
  | Some i -> List.map (fun (n, _, _) -> last_part n) i.ctors
  | None -> []

(* a type of the prelude *)
let define_type c name rhs =
  let add d = c.tenv <- SMap.add name d c.tenv in
  let n, body, is_sum = split_type_def rhs in
  if is_sum then begin
    let d = new_decl name n true in
    add (D d);
    d.cnames <- ctor_names c name;
    d.ctors <- sum_ctors c n body
  end
  else add (Alias (n, conv_type ~nparams:n c None body))

let define_effect c name k =
  let d = new_decl name k false in
  c.effect_decls <- d :: c.effect_decls;
  c.tenv <- SMap.add name (D d) c.tenv

(* the type of a built-in, instantiated *)
let prim_type c name sg =
  let sch =
    match Hashtbl.find_opt c.prim_types name with
    | Some s -> s
    | None ->
      let saved = c.cur_ns in
      c.cur_ns <- None;
      let s =
        Fun.protect
          ~finally:(fun () -> c.cur_ns <- saved)
          (fun () ->
            let src = Source.make (sf "<builtin %s>" name) sg in
            annotation_scheme c (Desugar.lower_ty [] [] (Parser.parse_type_text src)))
      in
      Hashtbl.replace c.prim_types name s;
      s
  in
  let t, _, _ = instantiate c.level sch in
  t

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
