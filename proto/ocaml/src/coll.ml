(* Built-ins of Map, Set and List (reference "Map", "Set", "List"). A Map is a weight-balanced tree (Adams; delta 3,
   ratio 2). Keys are evaluated when put in; values stay lazy. *)
open Value

let force = Eval.force
let size = function Leaf -> 0 | Node (n, _, _, _, _) -> n
let node k v l r = Node (1 + size l + size r, k, v, l, r)
let delta = 3
let ratio = 2

let single_l k v l = function Node (_, rk, rv, rl, rr) -> node rk rv (node k v l rl) rr | r -> node k v l r
let double_l k v l = function
  | Node (_, rk, rv, Node (_, xk, xv, xl, xr), rr) -> node xk xv (node k v l xl) (node rk rv xr rr)
  | r -> single_l k v l r
let single_r k v l r = match l with Node (_, lk, lv, ll, lr) -> node lk lv ll (node k v lr r) | _ -> node k v l r
let double_r k v l r =
  match l with
  | Node (_, lk, lv, ll, Node (_, xk, xv, xl, xr)) -> node xk xv (node lk lv ll xl) (node k v xr r)
  | _ -> single_r k v l r

let balance k v l r =
  let sl = size l and sr = size r in
  if sl + sr <= 1 then node k v l r
  else if sr > delta * sl then
    match r with
    | Node (_, _, _, rl, rr) when size rl < ratio * size rr -> single_l k v l r
    | _ -> double_l k v l r
  else if sl > delta * sr then
    match l with
    | Node (_, _, _, ll, lr) when size lr < ratio * size ll -> single_r k v l r
    | _ -> double_r k v l r
  else node k v l r

let num t = match force t with (Int _ | Rat _) as n -> n | _ -> Diag.internal "not a Num"
let text t = match force t with Text s -> s | _ -> Diag.internal "not a Text"

(* call compare and turn the Order into -1, 0, 1; without the machine for the numbers and texts themselves *)
let ord c a b =
  match force c with
  | Prim ({ op = Num_compare; _ }, [||]) -> let x = num a in Int.compare (Num.compare x (num b)) 0
  | Prim ({ op = Text_compare; _ }, [||]) -> let x = text a in Int.compare (String.compare x (text b)) 0
  | f -> (
    match Eval.apply f [| a; b |] with
    | Con (i, _) -> i.tag - 1
    | _ -> Diag.internal "compare did not return an Order")

(* an unevaluated application of f to the arguments *)
let app_codes = Array.init 4 (fun n -> App (Ref (0, 0), Array.init n (fun i -> Ref (0, i + 1))))
let lazy_app f args =
  { v = Delay (app_codes.(Array.length args), { vals = Array.append [| f |] args; up = nil_env }); m = 0 }
let app1 f a = { v = Delay (app_codes.(1), { vals = [| f; a |]; up = nil_env }); m = 0 }
let app2 f a b = { v = Delay (app_codes.(2), { vals = [| f; a; b |]; up = nil_env }); m = 0 }

(* the value for a key that is already there: the new one, the old one, or f applied to new and old, or old and new *)
type combine = New | Old | With of thunk | With_old of thunk

let combine how nv ov =
  match how with New -> nv | Old -> ov | With f -> app2 f nv ov | With_old f -> app2 f ov nv

let rec insert c how k v = function
  | Leaf -> Node (1, k, v, Leaf, Leaf)
  | Node (n, tk, tv, l, r) ->
    let o = ord c k tk in
    if o < 0 then balance tk tv (insert c how k v l) r
    else if o > 0 then balance tk tv l (insert c how k v r)
    else Node (n, k, combine how v tv, l, r)

let rec min_kv = function Node (_, k, v, Leaf, _) -> (k, v) | Node (_, _, _, l, _) -> min_kv l | Leaf -> assert false
let rec max_kv = function Node (_, k, v, _, Leaf) -> (k, v) | Node (_, _, _, _, r) -> max_kv r | Leaf -> assert false
let rec delete_min = function
  | Node (_, _, _, Leaf, r) -> r
  | Node (_, k, v, l, r) -> balance k v (delete_min l) r
  | Leaf -> Leaf
let rec delete_max = function
  | Node (_, _, _, l, Leaf) -> l
  | Node (_, k, v, l, r) -> balance k v l (delete_max r)
  | Leaf -> Leaf

let glue l r =
  if l = Leaf then r
  else if r = Leaf then l
  else if size l > size r then let k, v = max_kv l in balance k v (delete_max l) r
  else let k, v = min_kv r in balance k v l (delete_min r)

let rec remove c k = function
  | Leaf -> Leaf
  | Node (_, tk, tv, l, r) ->
    let o = ord c k tk in
    if o < 0 then balance tk tv (remove c k l) r
    else if o > 0 then balance tk tv l (remove c k r)
    else glue l r

let rec find c k = function
  | Leaf -> None
  | Node (_, tk, tv, l, r) ->
    let o = ord c k tk in
    if o = 0 then Some tv else find c k (if o < 0 then l else r)

let has c k t = match find c k t with None -> false | Some _ -> true

let to_list t =
  let rec go t acc = match t with Leaf -> acc | Node (_, k, v, l, r) -> go l ((k, v) :: go r acc) in
  go t []

let of_sorted l =
  let a = Array.of_list l in
  let rec build lo hi =
    if lo >= hi then Leaf
    else
      let mid = (lo + hi) / 2 in
      let k, v = a.(mid) in
      node k v (build lo mid) (build (mid + 1) hi)
  in
  build 0 (Array.length a)

let tree t = match force t with Tree t -> t | _ -> Diag.internal "not a Map or a Set"

let whnf t = ignore (force t); t
let to_bool = function Con (i, _) -> i.tag = 0 | _ -> false
let small t = match Num.trunc (num t) with Int i -> i | n -> if Num.sign n < 0 then min_int else max_int
let to_pair t = match force t with Con (_, [| a; b |]) -> (a, b) | _ -> Diag.internal "not a Pair"
let maybe = function None -> !Rt.none | Some t -> Rt.some t
let holds p args = to_bool (Eval.apply p args)

(* the entries of two sorted lists by key: those only in a, only in b, and in both (from a) *)
let rec merge_lists c left right both a b acc =
  match (a, b) with
  | [], [] -> List.rev acc
  | x :: a, [] -> merge_lists c left right both a [] (if left then x :: acc else acc)
  | [], y :: b -> merge_lists c left right both [] b (if right then y :: acc else acc)
  | ((ka, _) as x) :: ra, ((kb, _) as y) :: rb ->
    let o = ord c ka kb in
    if o < 0 then merge_lists c left right both ra b (if left then x :: acc else acc)
    else if o > 0 then merge_lists c left right both a rb (if right then y :: acc else acc)
    else merge_lists c left right both ra rb (if both then x :: acc else acc)

let merge c ~left ~right ~both a b = of_sorted (merge_lists c left right both (to_list a) (to_list b) [])

(* a stable merge sort. List.stable_sort calls its compare through a closure *)
let rec merge_sorted c a b acc =
  match (a, b) with
  | [], l | l, [] -> List.rev_append acc l
  | x :: ra, y :: rb -> if ord c x y <= 0 then merge_sorted c ra b (x :: acc) else merge_sorted c a rb (y :: acc)

(* the first n elements, sorted, and the others *)
let rec sort_n c n l =
  match l with
  | x :: y :: r when n = 2 -> ((if ord c x y <= 0 then [ x; y ] else [ y; x ]), r)
  | x :: r when n = 1 -> ([ x ], r)
  | _ when n = 0 -> ([], l)
  | _ ->
    let a, r = sort_n c (n / 2) l in
    let b, r = sort_n c (n - (n / 2)) r in
    (merge_sorted c a b [], r)

let sort c l = fst (sort_n c (List.length l) l)

let rec map_values f = function
  | Leaf -> Leaf
  | Node (n, k, v, l, r) -> let l = map_values f l in Node (n, k, app1 f v, l, map_values f r)

let rec map_entries f = function
  | Leaf -> Leaf
  | Node (n, k, v, l, r) -> let l = map_entries f l in Node (n, k, app2 f k v, l, map_entries f r)

type part = Key | Val | Both

let rec filter_entries p part l acc =
  match l with
  | [] -> List.rev acc
  | ((k, v) as x) :: r ->
    let args = match part with Key -> [| k |] | Val -> [| v |] | Both -> [| k; v |] in
    filter_entries p part r (if holds p args then x :: acc else acc)

let filter p part t = of_sorted (filter_entries p part (to_list t) [])
let rec all_in c l t = match l with [] -> true | (k, _) :: r -> has c k t && all_in c r t

let rec add_entries c how l t =
  match l with [] -> t | (k, v) :: r -> add_entries c how r (insert c how k v t)

let rec add_pairs c how l t =
  match l with
  | [] -> t
  | p :: r -> let k, v = to_pair p in add_pairs c how r (insert c how (whnf k) v t)

let rec add_keys c l t =
  match l with [] -> t | x :: r -> add_keys c r (insert c Old (whnf x) Rt.unit_th t)

let rec best c o l b = match l with [] -> b | y :: r -> best c o r (if ord c y b = o then y else b)
let rec fold_keys f l acc = match l with [] -> acc | (k, _) :: r -> fold_keys f r (whnf (app2 f acc k))
let rec drop k l = if k <= 0 then l else match l with _ :: r -> drop (k - 1) r | [] -> []
