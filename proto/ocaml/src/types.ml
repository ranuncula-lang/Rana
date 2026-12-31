(* Types and unification.

   Sum types are named types (TCon); only when unified with a function type are they unfolded one level into the
   Scott-encoded form (-> arm1 arm2 ... r), r a fresh type variable per unfolding. Types are graphs with shared nodes:
   each composite node has a number, so that traversals visit it once. *)
type ty =
  | TVar of tvar
  | TRigid of rigid
  | TCon of decl * ty list * int
  | TFun of ty * ty * int
  | TParam of int                  (* %n inside a type definition (0-based) *)
  | TApp of ty * ty * int          (* a type variable applied to a type: `_m a` *)
  | TEmpty                         (* the empty effect row {} *)
  | TExt of ty * ty * int          (* an effect row: one effect and the rest *)
  | Unbound                        (* the link of a type variable that is not bound *)

and tvar = { vid : int; mutable level : int; hint : string; mutable link : ty } (* hint "": none *)
and rigid = { rid : int; rname : string }

(* a type name: built-in, a sum type, or an effect *)
and decl = {
  dname : string;
  arity : int;
  is_sum : bool;
  dns : string list option;
  mutable ctors : ty list list;
  mutable cnames : string list;
}

type tdef = D of decl | Alias of int * ty

exception Unify_fail

(* the level of generalized variables. It fits in the 31-bit int of wasm *)
let generic = 0x3fffffff

(* numbers of type variables, rigid variables and nodes *)
let counter = ref 0
let next () = incr counter; !counter

let new_decl ?dns dname arity is_sum = { dname; arity; is_sum; dns; ctors = []; cnames = [] }
let fresh_tvar level hint = { vid = next (); level; hint; link = Unbound }
let fresh_var ?(hint = "") level = TVar (fresh_tvar level hint)
let new_rigid rname = { rid = next (); rname }
let tcon d args = TCon (d, args, if args = [] then 0 else next ())
let tfun a b = TFun (a, b, next ())
let tapp a b = TApp (a, b, next ())
let text a b = TExt (a, b, next ())

(* ---- the trail of changes that rollback undoes ---- *)
type undo = Link of tvar * ty | Level of tvar * int

let trail : undo list ref = ref []
let trail_len = ref 0
let push_undo u = trail := u :: !trail; incr trail_len
let mark () = !trail_len

let rollback m =
  while !trail_len > m do
    (match !trail with
     | Link (v, t) :: r -> v.link <- t; trail := r
     | Level (v, l) :: r -> v.level <- l; trail := r
     | [] -> assert false);
    decr trail_len
  done

let clear_trail () = trail := []; trail_len := 0

let rec prune t =
  match t with
  | TVar { link = Unbound; _ } -> t
  | TVar v ->
    let r = prune v.link in
    (match v.link with
     | TVar { link = Unbound; _ } -> ()
     | TVar _ -> push_undo (Link (v, v.link)); v.link <- r
     | _ -> ());
    r
  | TApp (f, x, _) -> (
    match prune f with
    | TCon (d, args, _) -> tcon d (args @ [ x ])
    | f1 -> if f1 == f then t else tapp f1 x)
  | _ -> t

(* the number of a composite node, or 0 *)
let node_id = function TFun (_, _, i) | TApp (_, _, i) | TExt (_, _, i) | TCon (_, _, i) -> i | _ -> 0

(* the nodes already visited. The first ones are not recorded: small types need no table *)
type 'a memo = { mutable steps : int; tbl : (int, 'a) Hashtbl.t Lazy.t }

let warmup = 48
let new_memo () = { steps = 0; tbl = lazy (Hashtbl.create 64) }

let visited m i =
  i <> 0
  &&
  (m.steps <- m.steps + 1;
   m.steps > warmup
   &&
   let t = Lazy.force m.tbl in
   Hashtbl.mem t i || (Hashtbl.add t i (); false))

let visited_pair (m : unit memo) (pairs : (int * int, unit) Hashtbl.t Lazy.t) i j =
  i <> 0 && j <> 0
  &&
  (m.steps <- m.steps + 1;
   m.steps > warmup
   &&
   let t = Lazy.force pairs in
   Hashtbl.mem t (i, j) || (Hashtbl.add t (i, j) (); false))

let new_pairs () = lazy (Hashtbl.create 64)
let fun_chain ps r = List.fold_right tfun ps r

let rec subst_params t args =
  let go x = subst_params x args in
  match prune t with
  | TParam i -> List.nth args i
  | TCon (d, a, _) -> tcon d (List.map go a)
  | TFun (a, b, _) -> tfun (go a) (go b)
  | TApp (f, x, _) -> tapp (go f) (go x)
  | TExt (l, r, _) -> text (go l) (go r)
  | t -> t

let arms_of d args r = List.map (fun fields -> fun_chain (List.map (fun f -> subst_params f args) fields) r) d.ctors

let unfold d args level =
  let r = fresh_var ~hint:"r" level in
  fun_chain (arms_of d args r) r

(* visit the children of a node *)
let iter_children f = function
  | TFun (a, b, _) | TApp (a, b, _) | TExt (a, b, _) -> f a; f b
  | TCon (_, args, _) -> List.iter f args
  | _ -> ()

let occurs_adjust v t0 =
  let seen = new_memo () in
  let rec go t1 =
    match prune t1 with
    | TVar u ->
      if u == v then raise Unify_fail;
      if u.level > v.level then begin
        push_undo (Level (u, u.level));
        u.level <- v.level
      end
    | t -> if not (visited seen (node_id t)) then iter_children go t
  in
  go t0

let bind v t =
  occurs_adjust v t;
  push_undo (Link (v, Unbound));
  v.link <- t

let rec row_tail r = match prune r with TExt (_, rest, _) -> row_tail rest | t -> t

let rec row_items r =
  match prune r with TExt (l, rest, _) -> let ls, t = row_items rest in (l :: ls, t) | t -> ([], t)

(* find the effect d in a row, extending its tail if needed: the effect and the rest *)
let rec rewrite d row =
  match prune row with
  | TExt (l, rest, _) -> (
    match prune l with
    | TCon (d1, _, _) when d1 == d -> (l, rest)
    | _ -> let lf, rest1 = rewrite d rest in (lf, text l rest1))
  | TVar v ->
    let lf = tcon d (List.init d.arity (fun _ -> fresh_var v.level)) in
    let beta = fresh_var ~hint:"r" v.level in
    bind v (text lf beta);
    (lf, beta)
  | _ -> raise Unify_fail

let rec split_last = function [ x ] -> ([], x) | x :: r -> let i, l = split_last r in (x :: i, l) | [] -> raise Unify_fail

let unify a0 b0 =
  let m = new_memo () and pairs = new_pairs () in
  let rec go a0 b0 =
    let a = prune a0 and b = prune b0 in
    if not (visited_pair m pairs (node_id a) (node_id b)) then
      match (a, b) with
      | TVar x, TVar y when x == y -> ()
      | TVar x, _ -> bind x b
      | _, TVar y -> bind y a
      | TFun (a1, b1, _), TFun (a2, b2, _) -> go a1 a2; go b1 b2
      | TCon (d1, x, _), TCon (d2, y, _) ->
        if d1 != d2 || List.compare_lengths x y <> 0 then raise Unify_fail;
        List.iter2 go x y
      | TRigid r1, TRigid r2 when r1 == r2 -> ()
      | TApp (f1, x1, _), TApp (f2, x2, _) -> go f1 f2; go x1 x2
      | TApp (f, x, _), TCon (d, args, _) | TCon (d, args, _), TApp (f, x, _) ->
        let init, last = split_last args in
        go f (tcon d init);
        go x last
      | TEmpty, TEmpty -> ()
      | TExt (l, r, _), other | other, TExt (l, r, _) -> ext l r other
      | _ -> raise Unify_fail
  (* the order of effects does not matter *)
  and ext l r other =
    let d = match prune l with TCon (d, _, _) -> d | _ -> raise Unify_fail in
    let tail = row_tail r in
    let l2, rest2 = rewrite d other in
    (match tail with TVar { link = Unbound; _ } -> () | TVar _ -> raise Unify_fail | _ -> ());
    go l l2;
    go r rest2
  in
  go a0 b0

(* Place a value (actual) at a position of type expected. A function-typed value cannot be placed at a sum-type
   position; a sum-type value at a function-type position is checked by unfolding. Reversed at argument positions. *)
let rec unify_flow expected actual =
  match (prune expected, prune actual) with
  | TCon (d, _, _), TFun _ when d.is_sum -> raise Unify_fail
  | TFun (a1, b1, _), TFun (a2, b2, _) -> unify_flow a2 a1; unify_flow b1 b2
  | TCon (d1, x, _), TCon (d2, y, _) when d1 == d2 && List.compare_lengths x y = 0 -> List.iter2 unify_flow x y
  | e, a -> unify e a

(* Match an annotation (expected) against the type of a definition (actual): at positions checked against a sum type,
   the return type r of the unfolded sum type becomes a rigid type variable. *)
let rec unify_check expected actual =
  match (prune expected, prune actual) with
  | TFun (a1, b1, _), TFun (a2, b2, _) -> unify_flow a2 a1; unify_check b1 b2
  | TCon (d, args, _), (TFun _ as a) when d.is_sum ->
    let r = TRigid (new_rigid "r") in
    unify_check (fun_chain (arms_of d args r) r) a
  | TCon (d1, x, _), TCon (d2, y, _) when d1 == d2 && List.compare_lengths x y = 0 -> List.iter2 unify_check x y
  | e, a -> unify e a

(* ---- traversal ---- *)
let free_vars t0 : tvar list =
  let acc = ref [] in
  let seen = new_memo () in
  let rec go t1 =
    match prune t1 with
    | TVar v -> if not (List.memq v !acc) then acc := v :: !acc
    | t -> if not (visited seen (node_id t)) then iter_children go t
  in
  go t0;
  List.rev !acc

let rigids t0 : rigid list =
  let acc = ref [] in
  let seen = new_memo () in
  let rec go t1 =
    match prune t1 with
    | TRigid r -> if not (List.memq r !acc) then acc := r :: !acc
    | t -> if not (visited seen (node_id t)) then iter_children go t
  in
  go t0;
  !acc

(* replace where f gives a type; copies the structure (shared nodes once). A node without changes is kept *)
let copy_type f t0 =
  let memo = new_memo () in
  let rec go t1 =
    let t = prune t1 in
    match f t with
    | Some r -> r
    | None -> (
      match node_id t with
      | 0 -> t
      | i ->
        memo.steps <- memo.steps + 1;
        if memo.steps <= warmup then node t
        else begin
          let tbl = Lazy.force memo.tbl in
          match Hashtbl.find_opt tbl i with
          | Some r -> r
          | None -> let r = node t in Hashtbl.replace tbl i r; r
        end)
  and node t =
    match t with
    | TFun (a, b, _) -> let a1 = go a in let b1 = go b in if a1 == a && b1 == b then t else tfun a1 b1
    | TExt (a, b, _) -> let a1 = go a in let b1 = go b in if a1 == a && b1 == b then t else text a1 b1
    | TCon (d, args, _) ->
      let args1 = List.map go args in
      if List.for_all2 ( == ) args args1 then t else tcon d args1
    | TApp (a, b, _) -> (
      let a1 = go a in
      let b1 = go b in
      match a1 with
      | TCon (d, args, _) -> tcon d (args @ [ b1 ])
      | _ -> if a1 == a && b1 == b then t else tapp a1 b1)
    | t -> t
  in
  go t0

let generalize t level = List.iter (fun v -> if v.level > level then v.level <- generic) (free_vars t)

(* equal; var decides whether two type variables are *)
let equal_with var a0 b0 =
  let m = new_memo () and pairs = new_pairs () in
  let rec go a1 b1 =
    let a = prune a1 and b = prune b1 in
    a == b && (match a with TVar _ -> false | _ -> node_id a = 0)
    || visited_pair m pairs (node_id a) (node_id b)
    ||
    match (a, b) with
    | TVar x, TVar y -> var x y
    | TFun (a1, b1, _), TFun (a2, b2, _) | TApp (a1, b1, _), TApp (a2, b2, _) | TExt (a1, b1, _), TExt (a2, b2, _) ->
      go a1 a2 && go b1 b2
    | TCon (d1, x, _), TCon (d2, y, _) -> d1 == d2 && List.compare_lengths x y = 0 && List.for_all2 go x y
    | TRigid r1, TRigid r2 -> r1 == r2
    | TEmpty, TEmpty -> true
    | _ -> false
  in
  go a0 b0

(* equal up to renaming of type variables *)
let alpha_eq a b =
  let m = ref [] in
  equal_with
    (fun x y ->
      match List.assq_opt x !m with
      | Some y1 -> y1 == y
      | None -> if List.exists (fun (_, y1) -> y1 == y) !m then false else (m := (x, y) :: !m; true))
    a b

let same_type a b = equal_with (fun x y -> x == y) a b

(* A canonical fingerprint of types (equal up to the naming of variables iff the fingerprints are equal), linear in the
   size of the type as a graph: variables are numbered by first appearance, nodes are interned, and the definitions of
   new nodes are appended to buf *)
type sig_state = {
  sv : (int, int) Hashtbl.t; sn : (string, int) Hashtbl.t; smemo : (int, int) Hashtbl.t; sbuf : Buffer.t;
}

let new_sig () = { sv = Hashtbl.create 8; sn = Hashtbl.create 16; smemo = Hashtbl.create 16; sbuf = Buffer.create 64 }

let type_sig st t0 =
  let intern key =
    match Hashtbl.find_opt st.sn key with
    | Some i -> i
    | None ->
      let i = Hashtbl.length st.sn in
      Hashtbl.replace st.sn key i;
      Buffer.add_string st.sbuf (Printf.sprintf "%d=%s;" i key);
      i
  in
  let rec go t1 =
    let t = prune t1 in
    let id = node_id t in
    match t with
    | TVar v ->
      let n =
        match Hashtbl.find_opt st.sv v.vid with
        | Some n -> n
        | None -> let n = Hashtbl.length st.sv in Hashtbl.replace st.sv v.vid n; n
      in
      intern ("v" ^ string_of_int n)
    | _ when id <> 0 && Hashtbl.mem st.smemo id -> Hashtbl.find st.smemo id
    | _ ->
      let ids l = String.concat "," (List.map (fun x -> string_of_int (go x)) l) in
      let key =
        match t with
        | TRigid r -> Printf.sprintf "r%s#%d" r.rname r.rid
        | TCon (d, args, _) -> Printf.sprintf "c%s(%s)" d.dname (ids args)
        | TFun (a, b, _) -> Printf.sprintf "f(%s)" (ids [ a; b ])
        | TApp (a, b, _) -> Printf.sprintf "a(%s)" (ids [ a; b ])
        | TExt (a, b, _) -> Printf.sprintf "x(%s)" (ids [ a; b ])
        | TParam i -> "p" ^ string_of_int i
        | _ -> "e"
      in
      let i = intern key in
      if id <> 0 then Hashtbl.replace st.smemo id i;
      i
  in
  go t0

(* ---- printing ---- *)
let letter k = String.make 1 (Char.chr (97 + (k mod 26))) ^ if k >= 26 then string_of_int (k / 26) else ""
let show_budget = 400

type names = (int, string) Hashtbl.t

let new_names () : names = Hashtbl.create 8

let show ?names t0 =
  let names = match names with Some n -> n | None -> new_names () in
  let budget = ref show_budget in
  let used s = Hashtbl.fold (fun _ x acc -> acc || x = s) names false in
  let name_of v =
    match Hashtbl.find_opt names v.vid with
    | Some s -> s
    | None ->
      let hint = String.concat "" (String.split_on_char '#' v.hint) in
      let ok = hint <> "" && ((hint.[0] >= 'a' && hint.[0] <= 'z') || hint.[0] = '_') && not (used hint) in
      let rec first k = if used (letter k) then first (k + 1) else letter k in
      let cand = if ok then hint else first 0 in
      Hashtbl.replace names v.vid cand;
      cand
  in
  let paren c s = if c then "(" ^ s ^ ")" else s in
  (* prec: 0 top, 1 left of `->`, 2 argument of a type application *)
  let rec go t1 prec =
    decr budget;
    match prune t1 with
    | t when !budget < 0 && node_id t <> 0 -> "..."
    | TVar v -> name_of v
    | TRigid r -> r.rname
    | TParam i -> "%" ^ string_of_int (i + 1)
    | TCon (d, [], _) -> d.dname
    | TCon (d, [ row; a ], _) when d.dname = "Eff" && d.dns = None && d.arity = 2 ->
      let r = match prune row with (TEmpty | TExt _) as r -> go r 2 | t -> "{.." ^ go t 2 ^ "}" in
      let a = go a 2 in
      paren (prec >= 2) ("Eff " ^ r ^ " " ^ a)
    | TCon (d, args, _) ->
      let args = List.map (fun a -> go a 2) args in
      paren (prec >= 2) (d.dname ^ " " ^ String.concat " " args)
    | TApp (f, x, _) ->
      let f = go f 1 in
      let x = go x 2 in
      paren (prec >= 2) (f ^ " " ^ x)
    | TFun (a, b, _) ->
      let a = go a 1 in
      let b = go b 0 in
      paren (prec >= 1) (a ^ " -> " ^ b)
    | (TEmpty | TExt _) as r ->
      let ls, tail = row_items r in
      let key s = if s <> "" && s.[0] = '(' then String.sub s 1 (String.length s - 1) else s in
      let items0 = List.stable_sort (fun x y -> compare (key x) (key y)) (List.map (fun l -> go l 2) ls) in
      let io, rest = List.partition (fun s -> s = "Io") items0 in
      let tl = match prune tail with TEmpty -> [] | t -> [ ".." ^ go t 2 ] in
      "{" ^ String.concat " " (io @ rest @ tl) ^ "}"
    | Unbound -> "?"
  in
  go t0 0
