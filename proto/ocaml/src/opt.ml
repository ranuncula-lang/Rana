(* A simplifier of core code before it is compiled, so that the dictionary passing of implementations (`<` on Num
   takes `partial-compare @Num` and builds `Some order`) costs no more than a direct call of the built-in.

   Every step keeps the meaning under call-by-need: work is never duplicated (only functions and atoms are copied, and
   a binding is moved into its body only when it is used once and not under a lambda), a binding that is never used is
   dropped (it would never be evaluated), and a constructor with strict fields is never taken apart at compile time
   (building it would evaluate them).

   - holes are replaced by the implementation the checker chose;
   - a call of a small non-recursive global function is inlined (its binders renamed);
   - `(\x. b) a` becomes `let x = a in b`; `(let bs in f) a` becomes `let bs in f a`;
   - a binding to an atom (global, literal, built-in, constructor) or to another variable is substituted;
   - a match on a known constructor becomes the arm applied to the fields. *)
open Core
module M = Map.Make (Int)

(* the largest body (in nodes) of a global that is inlined, and the depth of inlining inside inlined code *)
let max_size = 40
let max_depth = 4

type t = {
  bodies : (string, Core.t) Hashtbl.t;
  mutable next_id : int;                              (* fresh ids start above every id of the program *)
  stripped : (string, Core.t) Hashtbl.t;              (* holes replaced *)
  inlinable : (string, Core.t option) Hashtbl.t;
}

let fresh o = o.next_id <- o.next_id + 1; o.next_id

let iter f = function
  | Lam (_, b) -> f b
  | App (g, as_, _) -> f g; List.iter f as_
  | Let (bs, b) -> List.iter (fun (_, r) -> f r) bs; f b
  | Handle (cm, ops, pu, _) -> f cm; List.iter (fun (_, g, _) -> f g) ops; Option.iter (fun (g, _) -> f g) pu
  | Match (s, arms, _) -> f s; List.iter f arms
  | _ -> ()

(* apply f to the parts of a node *)
let map f c =
  match c with
  | Lam (ps, b) -> Lam (ps, f b)
  | App (g, as_, p) -> let g = f g in App (g, List.map f as_, p)
  | Let (bs, b) -> let bs = List.map (fun (i, r) -> (i, f r)) bs in Let (bs, f b)
  | Handle (cm, ops, pu, p) ->
    let cm = f cm in
    let ops = List.map (fun (k, g, w) -> (k, f g, w)) ops in
    Handle (cm, ops, Option.map (fun (g, w) -> (f g, w)) pu, p)
  | Match (s, arms, p) -> let s = f s in Match (s, List.map f arms, p)
  | _ -> c

exception Found

(* the number of nodes, counting up to limit *)
let size c limit =
  let n = ref 0 in
  let rec go c = incr n; if !n >= limit then raise_notrace Found; iter go c in
  (try go c with Found -> ());
  !n

let mentions c k =
  let rec go = function Global (g, _) -> if g = k then raise_notrace Found | c -> iter go c in
  try go c; false with Found -> true

(* a copy with fresh binders *)
let rec rename o c m =
  match c with
  | Local (id, p) -> ( match M.find_opt id m with Some j -> Local (j, p) | None -> c)
  | Lam (ps, b) ->
    let ps2 = List.map (fun _ -> fresh o) ps in
    Lam (ps2, rename o b (List.fold_left2 (fun m a b -> M.add a b m) m ps ps2))
  | Let (bs, b) ->
    let m2 = List.fold_left (fun m (i, _) -> M.add i (fresh o) m) m bs in
    Let (List.map (fun (i, r) -> (M.find i m2, rename o r m2)) bs, rename o b m2)
  | _ -> map (fun c -> rename o c m) c

let rec strip o c =
  match c with
  | Hole { target = Unset } -> c
  | Hole h -> rename o (strip o h.target) M.empty (* a target can be shared *)
  | _ -> map (strip o) c

let stripped_body o k =
  match Hashtbl.find_opt o.stripped k with
  | Some b -> b
  | None ->
    let b = strip o (Hashtbl.find o.bodies k) in
    Hashtbl.replace o.stripped k b;
    b

(* the globals that may be inlined: small functions (or aliases of atoms) that do not mention themselves *)
let inline_body o k =
  match Hashtbl.find_opt o.inlinable k with
  | Some r -> r
  | None ->
    let r =
      if not (Hashtbl.mem o.bodies k) then None
      else
        match stripped_body o k with
        | Lam _ as b when size b (max_size + 1) <= max_size && not (mentions b k) -> Some b
        | Global (g, _) as b when g <> k -> Some b
        | (Prim _ | Con _) as b -> Some b
        | _ -> None
    in
    Hashtbl.replace o.inlinable k r;
    r

(* the constructor that code stands for, if it is one *)
let con_of o = function
  | Con (i, _) -> Some i
  | Global (k, _) -> ( match Hashtbl.find_opt o.bodies k with Some (Con (i, _)) -> Some i | _ -> None)
  | _ -> None

let is_atom = function Global _ | Lit _ | Prim _ | Con _ | Perform _ -> true | _ -> false

(* whether c introduces a variable (so that a copy would repeat its id) *)
let binds c =
  let rec go = function Lam _ | Let _ | Handle _ -> raise_notrace Found | c -> iter go c in
  try go c; false with Found -> true

(* how often the variable occurs: 0, 1, or 2 for more (an occurrence under a lambda or a handler counts as 2) *)
let occ c id =
  let n = ref 0 in
  let rec go under c =
    if !n < 2 then
      match c with
      | Local (i, _) -> if i = id then n := !n + if under then 2 else 1
      | Lam (_, b) -> go true b
      | Let (bs, b) -> List.iter (fun (_, r) -> go true r) bs; go under b
      | Handle _ -> iter (go true) c
      | Match (s, arms, _) ->
        go under s;
        (* one arm runs, once (an arm that is a lambda is applied to the fields once) *)
        let saved = !n in
        let most = ref 0 in
        List.iter
          (fun a ->
            n := 0;
            (match a with Lam (_, b) -> go under b | _ -> go under a);
            most := max !most !n)
          arms;
        n := saved + !most
      | _ -> iter (go under) c
  in
  go false c;
  !n

(* the places where id is written (0, 1, or 2 for two or more), whichever arms run *)
let places c id =
  let n = ref 0 in
  let rec go c = if !n < 2 then match c with Local (i, _) -> if i = id then incr n | _ -> iter go c in
  go c;
  !n

let free_in c ids = List.exists (fun (i, _) -> places c i > 0) ids

(* replace variables (no further simplification) *)
let rec subst c s =
  match c with
  | Local (id, _) -> ( match M.find_opt id s with Some r -> r | None -> c)
  | Global _ | Lit _ | Prim _ | Con _ | Perform _ -> c
  | _ -> map (fun c -> subst c s) c

let subst c s = if M.is_empty s then c else subst c s

let rec take n l = if n = 0 then [] else match l with x :: r -> x :: take (n - 1) r | [] -> []
let rec drop n l = if n = 0 then l else match l with _ :: r -> drop (n - 1) r | [] -> []

let rec simp o c s depth =
  match c with
  | Local (id, _) -> ( match M.find_opt id s with Some r -> r | None -> c)
  | App (f, as_, p) ->
    let f = simp o f s depth in
    app o f (List.map (fun a -> simp o a s depth) as_) p depth
  | Let (bs, b) -> let_ o bs b s depth
  | Match (sc, arms, p) ->
    let sc = simp o sc s depth in
    match_on o sc (List.map (fun a -> simp o a s depth) arms) p depth
  | _ -> map (fun c -> simp o c s depth) c

(* an application of simplified parts *)
and app o f as_ p depth =
  if as_ = [] then f
  else
    match f with
    | App (g, as0, _) -> app o g (as0 @ as_) p depth
    | Global (k, _) when depth > 0 -> (
      match inline_body o k with
      | Some b -> app o (rename o b M.empty) as_ p (depth - 1)
      | None -> App (f, as_, p))
    | Lam (ps, b) ->
      let np = List.length ps and na = List.length as_ in
      let n = min np na in
      let bs = List.combine (take n ps) (take n as_) in
      let inner = if n < np then Lam (drop n ps, b) else b in
      let body = if n < na then App (inner, drop n as_, p) else inner in
      (* the parameters are fresh (inlined copies are renamed; parameters are unique in the program) *)
      simp o (Let (bs, body)) M.empty depth
    | Let (bs, b) when not (List.exists (fun a -> free_in a bs) as_) -> Let (bs, app o b as_ p depth)
    | _ -> App (f, as_, p)

and let_ o bs body s depth =
  let added = ref M.empty in
  let kept =
    List.filter_map
      (fun (i, r) ->
        let r2 = simp o r s depth in
        let known =
          match r2 with Local (j, _) -> not (List.mem_assoc j bs) | _ -> is_atom r2
        in
        if known then begin added := M.add i r2 !added; None end else Some (i, r2))
      bs
  in
  (* substitutions found above also apply to the other right sides *)
  let kept = List.map (fun (i, r) -> (i, subst r !added)) kept in
  let s2 = M.union (fun _ _ r -> Some r) s !added in
  let b = simp o body s2 depth in
  (* A binding used once (not under a lambda) and not by the other bindings moves into the body. Used once may mean
     once in each of several arms of a match: it is then copied into each, so only a small one moves (a large one would
     be copied again at every level of nesting: exponential in the number of arms). One never used, even by itself
     only, is dropped *)
  let rec settle b rest =
    let candidate (i, r) =
      (not (List.exists (fun (j, x) -> j <> i && places x i > 0) rest))
      &&
      let n = occ b i in
      n = 0 || (n = 1 && places r i = 0 && (places b i = 1 || size r (max_size + 1) <= max_size))
    in
    match List.find_opt candidate rest with
    | Some (i, r) ->
      let b = if occ b i = 1 then simp o (subst b (M.singleton i r)) M.empty 0 else b in
      settle b (List.filter (fun (j, _) -> j <> i) rest)
    | None -> if rest = [] then b else Let (rest, b)
  in
  settle b kept

(* a match of simplified parts *)
and match_on o sc arms p depth =
  let n = List.length arms in
  let known = match sc with App (f, _, _) -> con_of o f | c -> con_of o c in
  match (sc, known) with
  | (Con _ | Global _), Some i when i.arity = 0 && i.tag < n -> List.nth arms i.tag
  | App (_, args, ap), Some i when List.length args = i.arity && (not (Value.any_strict i)) && i.tag < n ->
    app o (List.nth arms i.tag) args ap depth
  | Let (bs, b), _ when not (List.exists (fun a -> free_in a bs) arms) -> Let (bs, match_on o b arms p depth)
  | Match (isc, iarms, ip), _ -> (
    (* a match whose arms are all constants (`<` gives True or False from an Order): the outer arms go into it (an
       outer arm used by more than one inner arm is copied when it is small, or shared when it binds nothing: Compile
       translates equal arms of a match once) *)
    let tags =
      List.map (fun a -> match con_of o a with Some i when i.arity = 0 && i.tag < n -> i.tag | _ -> -1) iarms
    in
    let copied t =
      List.length (List.filter (( = ) t) tags) = 1
      ||
      let a = List.nth arms t in
      size a (max_size + 1) <= max_size || not (binds a)
    in
    if List.for_all (fun t -> t >= 0 && copied t) tags then Match (isc, List.map (List.nth arms) tags, ip)
    else Match (sc, arms, p))
  | _ -> Match (sc, arms, p)

let optimize o k =
  let c = ref (stripped_body o k) in
  for _ = 1 to 3 do c := simp o !c M.empty max_depth done;
  !c

let create (prog : program) last_id =
  let bodies = Hashtbl.create 4096 in
  List.iter (fun (k, b) -> Hashtbl.replace bodies k b) prog.defs;
  { bodies; next_id = last_id; stripped = Hashtbl.create 256; inlinable = Hashtbl.create 256 }
