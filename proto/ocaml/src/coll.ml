(* Built-ins of Map, Set and List (reference "Map", "Set", "List"). A Map is a weight-balanced tree (Adams; delta 3,
   ratio 2). Keys are evaluated when put in; values stay lazy. *)
open Value

let force = Machine.force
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

(* call compare and turn the Order into -1, 0, 1 *)
let ord c a b =
  match Machine.apply (force c) [| a; b |] with
  | Con (i, _) -> i.tag - 1
  | _ -> Diag.internal "compare did not return an Order"

let rec insert c combine k v = function
  | Leaf -> Node (1, k, v, Leaf, Leaf)
  | Node (n, tk, tv, l, r) ->
    let o = ord c k tk in
    if o < 0 then balance tk tv (insert c combine k v l) r
    else if o > 0 then balance tk tv l (insert c combine k v r)
    else Node (n, k, combine v tv, l, r)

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

(* an unevaluated application of f to the arguments *)
let app_codes = Array.init 4 (fun n -> App (Ref (0, 0), Array.init n (fun i -> Ref (0, i + 1))))
let lazy_app f args =
  { v = Delay (app_codes.(Array.length args), { vals = Array.append [| f |] args; up = nil_env }); m = 0 }
let app1 f a = lazy_app f [| a |]
let app2 f a b = lazy_app f [| a; b |]
let whnf t = ignore (force t); t
let to_bool = function Con (i, _) -> i.tag = 0 | _ -> false
let call_bool p args = to_bool (Machine.apply p args)
let num t = match force t with (Int _ | Rat _) as n -> n | _ -> Diag.internal "not a Num"
let small t = match Num.trunc (num t) with Int i -> i | n -> if Num.sign n < 0 then min_int else max_int
let to_pair t = match force t with Con (_, [| a; b |]) -> (a, b) | _ -> Diag.internal "not a Pair"
let maybe = function None -> !Rt.none | Some t -> Rt.some t
let uncons t = match force t with Con (_, [| h; r |]) -> Some (h, r) | _ -> None

let merge c ~left ~right ~both a b =
  let rec go a b acc =
    match (a, b) with
    | [], [] -> List.rev acc
    | x :: a, [] -> go a [] (if left then x :: acc else acc)
    | [], y :: b -> go [] b (if right then y :: acc else acc)
    | ((ka, _) as x) :: ra, ((kb, _) as y) :: rb ->
      let o = ord c ka kb in
      if o < 0 then go ra b (if left then x :: acc else acc)
      else if o > 0 then go a rb (if right then y :: acc else acc)
      else go ra rb (if both then x :: acc else acc)
  in
  of_sorted (go a b [])

let keep nv _ = nv
let old _ ov = ov

(* the built-ins: name, arity, implementation *)
let list : (string * int * (thunk array -> value)) list =
  let self = Hashtbl.create 8 in
  let me n = Hashtbl.find self n in
  let range name stop =
    ( name, 2,
      fun a ->
        let x = num a.(0) in
        if stop (Num.compare x (num a.(1))) then !Rt.nil
        else Rt.cons a.(0) (app2 (me name) { v = Num.add x Num.one; m = 0 } a.(1)) )
  in
  let unit_th = Rt.unit_th in
  let l =
    [
      range "List.range" (fun c -> c > 0);
      range "#List.range-until" (fun c -> c >= 0);
      ( "#List.map", 2,
        fun a ->
          match uncons a.(1) with
          | None -> !Rt.nil
          | Some (h, t) -> Rt.cons (app1 a.(0) h) (app2 (me "#List.map") a.(0) t) );
      ( "#List.filter", 2,
        fun a ->
          let f = a.(0) in
          let p = force f in
          let rec go = function
            | None -> !Rt.nil
            | Some (h, t) -> if call_bool p [| h |] then Rt.cons h (app2 (me "#List.filter") f t) else go (uncons t)
          in
          go (uncons a.(1)) );
      ( "#List.unique", 3,
        fun a ->
          let c = a.(0) in
          let seen = tree a.(1) in
          let rec go = function
            | None -> !Rt.nil
            | Some (h, t) ->
              if find c h seen <> None then go (uncons t)
              else
                let seen = insert c old h unit_th seen in
                Rt.cons h (lazy_app (me "#List.unique") [| c; { v = Tree seen; m = 0 }; t |])
          in
          go (uncons a.(2)) );
      ( "#List.back-info", 2,
        fun a ->
          let n = small a.(0) in
          let xs = Machine.items a.(1) in
          let len = List.length xs in
          let rec drop k l = if k <= 0 then l else match l with _ :: r -> drop (k - 1) r | [] -> [] in
          Rt.pair { v = Int len; m = 0 } { v = Rt.list_of (drop (len - n) xs); m = 0 } );
      ( "#List.length", 1,
        fun a ->
          let rec go n = function None -> Int n | Some (_, t) -> go (n + 1) (uncons t) in
          go 0 (uncons a.(0)) );
      ( "#List.reverse", 1,
        fun a ->
          let rec go acc = function None -> acc | Some (h, t) -> go (Rt.cons h { v = acc; m = 0 }) (uncons t) in
          go !Rt.nil (uncons a.(0)) );
      ( "#List.fold", 3,
        fun a ->
          let f = a.(0) in
          let rec go acc = function
            | None -> Tail_force acc
            | Some (h, t) -> go (whnf (app2 f acc h)) (uncons t)
          in
          let l = a.(2) in
          a.(2) <- unit_th; (* so that the head of a long list is not kept alive *)
          go a.(1) (uncons l) );
      ( "List.sort-by", 2,
        fun a -> Rt.list_of (List.stable_sort (fun x y -> ord a.(0) x y) (Machine.items a.(1))) );
      ( "#List.best", 3,
        fun a ->
          let o = small a.(1) in
          match Machine.items a.(2) with
          | [] -> !Rt.none
          | x :: r -> Rt.some (List.fold_left (fun best y -> if ord a.(0) y best = o then y else best) x r) );
      ("Map.empty", 0, fun _ -> Tree Leaf);
      ("Map.singleton", 2, fun a -> Tree (node a.(0) a.(1) Leaf Leaf));
      ("#Map.insert-with", 5, fun a -> Tree (insert a.(0) (app2 a.(1)) a.(2) a.(3) (tree a.(4))));
      ("#Map.insert", 4, fun a -> Tree (insert a.(0) keep a.(1) a.(2) (tree a.(3))));
      ("#Map.remove", 3, fun a -> Tree (remove a.(0) a.(1) (tree a.(2))));
      ( "#Map.update", 4,
        fun a ->
          let t = tree a.(3) in
          let cur = maybe (find a.(0) a.(2) t) in
          match Machine.apply (force a.(1)) [| { v = cur; m = 0 } |] with
          | Con (_, [| v |]) -> Tree (insert a.(0) keep a.(2) v t)
          | _ -> Tree (remove a.(0) a.(2) t) );
      ("#Map.get", 3, fun a -> maybe (find a.(0) a.(1) (tree a.(2))));
      ("#Map.has?", 3, fun a -> Rt.bool (find a.(0) a.(1) (tree a.(2)) <> None));
      ("#Map.size", 1, fun a -> Int (size (tree a.(0))));
      ("Map.to-pairs", 1, fun a -> Rt.list (List.map (fun (k, v) -> Rt.pair k v) (to_list (tree a.(0)))));
      ("Map.keys", 1, fun a -> Rt.list_of (List.map fst (to_list (tree a.(0)))));
      ("#Map.values", 1, fun a -> Rt.list_of (List.map snd (to_list (tree a.(0)))));
      ( "#Map.map", 2,
        fun a ->
          let rec go = function Leaf -> Leaf | Node (n, k, v, l, r) -> Node (n, k, app1 a.(0) v, go l, go r) in
          Tree (go (tree a.(1))) );
      ( "#Map.map-with-key", 2,
        fun a ->
          let rec go = function Leaf -> Leaf | Node (n, k, v, l, r) -> Node (n, k, app2 a.(0) k v, go l, go r) in
          Tree (go (tree a.(1))) );
      ( "#Map.filter-with-key", 2,
        fun a ->
          let p = force a.(0) in
          Tree (of_sorted (List.filter (fun (k, v) -> call_bool p [| k; v |]) (to_list (tree a.(1))))) );
      ( "#Map.filter", 2,
        fun a ->
          let p = force a.(0) in
          Tree (of_sorted (List.filter (fun (_, v) -> call_bool p [| v |]) (to_list (tree a.(1))))) );
      ( "#Map.from-list-with", 3,
        fun a ->
          let add t p = let k, v = to_pair p in insert a.(0) (app2 a.(1)) (whnf k) v t in
          Tree (List.fold_left add Leaf (Machine.items a.(2))) );
      ( "#Map.from-list", 2,
        fun a ->
          let add t p = let k, v = to_pair p in insert a.(0) keep (whnf k) v t in
          Tree (List.fold_left add Leaf (Machine.items a.(1))) );
      ( "#Map.union-with", 4,
        fun a ->
          let add t (k, v) = insert a.(0) (fun bv av -> app2 a.(1) av bv) k v t in
          let l = to_list (tree a.(3)) in
          Tree (List.fold_left add (tree a.(2)) l) );
      ("Set.empty", 0, fun _ -> Tree Leaf);
      ("Set.singleton", 1, fun a -> Tree (node a.(0) unit_th Leaf Leaf));
      ( "#Set.from-list", 2,
        fun a -> Tree (List.fold_left (fun t x -> insert a.(0) old (whnf x) unit_th t) Leaf (Machine.items a.(1))) );
      ("#Set.insert", 3, fun a -> Tree (insert a.(0) old a.(1) unit_th (tree a.(2))));
      ("#Set.remove", 3, fun a -> Tree (remove a.(0) a.(1) (tree a.(2))));
      ("#Set.has?", 3, fun a -> Rt.bool (find a.(0) a.(1) (tree a.(2)) <> None));
      ("#Set.size", 1, fun a -> Int (size (tree a.(0))));
      ("#Set.to-list", 1, fun a -> Rt.list_of (List.map fst (to_list (tree a.(0)))));
      ( "#Set.union", 3,
        fun a -> Tree (merge a.(0) ~left:true ~right:true ~both:true (to_list (tree a.(1))) (to_list (tree a.(2)))) );
      ( "#Set.intersection", 3,
        fun a -> Tree (merge a.(0) ~left:false ~right:false ~both:true (to_list (tree a.(1))) (to_list (tree a.(2)))) );
      ( "#Set.difference", 3,
        fun a -> Tree (merge a.(0) ~left:true ~right:false ~both:false (to_list (tree a.(1))) (to_list (tree a.(2)))) );
      ( "#Set.subset?", 3,
        fun a ->
          let x = tree a.(1) and y = tree a.(2) in
          Rt.bool (size x <= size y && List.for_all (fun (k, _) -> find a.(0) k y <> None) (to_list x)) );
      ( "#Set.filter", 2,
        fun a ->
          let p = force a.(0) in
          Tree (of_sorted (List.filter (fun (k, _) -> call_bool p [| k |]) (to_list (tree a.(1))))) );
      ( "#Set.fold", 3,
        fun a ->
          let l = to_list (tree a.(2)) in
          Tail_force (List.fold_left (fun acc (k, _) -> whnf (app2 a.(0) acc k)) a.(1) l) );
    ]
  in
  List.iter
    (fun (name, parity, fn) ->
      let strict_args = Prim_sigs.strict_bits name parity in
      Hashtbl.replace self name { v = Prim ({ name; parity; strict_args; op = Prim_sigs.op name; fn }, Rt.no_args); m = 0 })
    l;
  l
