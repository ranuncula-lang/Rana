(* The size of what the evaluator can still reach, in bytes as the WASM versions lay it out: for hosts that do not tell
   how much of the heap is used. Each thunk carries the number of the last count, so a shared one is counted once. A
   value or an environment shared by several thunks is counted for each (but not what is in it), and what built-ins
   hold in OCaml variables is not seen. *)
open Value

exception Over

let epoch = ref 0
let thunks = ref 0

(* a block of n fields in the GC heap: header, length, tag *)
let block n = 20 + (4 * n)

type work = T of thunk | E of env | K of k

let count ~limit ~globals ks e v =
  incr epoch;
  let ep = !epoch in
  let bytes = ref 0. in
  let n = ref 0 in
  let add k = bytes := !bytes +. float_of_int k; if !bytes > limit then raise_notrace Over in
  let arr a w = add (block (Array.length a)); Array.fold_left (fun w t -> if t.m = ep then w else T t :: w) w a in
  let rec go = function
    | [] -> ()
    | T t :: w ->
      if t.m = ep then go w
      else begin
        t.m <- ep;
        incr n;
        add (block 2);
        go (value t.v w)
      end
    | E e :: w -> go (env e w)
    | K k :: w -> go (frames k w)
  and env e w = if Array.length e.vals = 0 then w else begin add (block 2); let w = arr e.vals w in env e.up w end
  and value v w =
    match v with
    | Int _ | Blackhole -> w
    | Rat (a, b) -> add (block 2 + block (Array.length a.m) + block (Array.length b.m)); w
    | Float _ -> add 24; w
    | Text s | Regex s | Bytes s -> add (24 + String.length s); w
    | Con (_, a) -> add (block 2); if Array.length a = 0 then w else arr a w
    | Clo (_, _, e, a) -> add (block 4); E e :: arr a w
    | Prim (_, a) | Io_op (_, a) | Io_act (_, a) -> add (block 2); arr a w
    | Array a -> arr a w
    | Seed _ -> add 120; w
    | Tree t -> tree t w
    | Delay (_, e) -> add (block 2); env e w
    | Ind (t, _) | Io_pure t | Io_all t | Tail_force t | Tail_run t -> add (block 2); T t :: w
    | Tail_need (t, r) -> T t :: rest r w
    | Io_then (a, b) -> add (block 2); T a :: T b :: w
    | Io_handle (t, h) -> add (block 7); T t :: arr h.fns w
    | Resumption r -> List.fold_left (fun w f -> frame f w) w r.frames
    | Io_resume (r, t) -> T t :: List.fold_left (fun w f -> frame f w) w r.frames
    | Tail_apply (v, a) -> value v (arr a w)
    | Tail_call (v, a, r) -> rest r (value v (arr a w))
  and list l w = List.fold_left (fun w t -> add (block 2); T t :: w) w l
  and texts l w = List.iter (fun s -> add (block 2 + 24 + String.length s)) l; w
  and rest r w =
    add (block 4);
    match r with
    | Items (l, _, a) -> list l (arr a w)
    | Join (t, l) -> T t :: texts l w
    | Join_item (t, l, u) -> T t :: T u :: texts l w
    | Join_end l -> texts l w
    | Filter (t, _) -> T t :: w
    | Filter_item (a, _, b, c) | Fold_fn (a, b, c) -> T a :: T b :: T c :: w
    | Fold (a, b) | Fold_item (a, b) -> T a :: T b :: w
    | Length _ -> w
    | Reverse v -> value v w
    | Redo (_, a) -> arr a w
  (* the nodes of a tree already counted in this count, by their key, are passed over *)
  and tree t w =
    match t with
    | Leaf -> w
    | Node (_, k, _, _, _) when k.m = ep -> w
    | Node (_, k, v, l, r) -> add (block 5); tree l (tree r (T k :: T v :: w))
  and frame f w =
    match f with
    | Base -> w
    | K_update (t, d, _) -> add (block 3); T t :: value d w
    | K_apply (a, _) -> add (block 2); arr a w
    | K_args (_, e, _) | K_select (_, e, _) -> add (block 3); env e w
    | K_prim (_, a, _, _) -> add (block 4); arr a w
    | K_again (s, l, _, _) ->
      add (block 5);
      let w = match s with Call (_, a) -> arr a w | Go_on (r, v) -> rest r (value v w) in
      List.fold_left (fun w v -> value v w) w l
    | K_switch (_, _, _, _, e, _) | K_if_lit (_, _, _, e, _) -> add (block 6); env e w
    | K_then (t, _) -> add (block 2); T t :: w
    | K_handle (h, _) -> add (block 7); arr h.fns w
    | K_all (a, b, _) -> List.fold_left (fun w t -> add (block 2); T t :: w) w (List.rev_append a b)
    | K_rest (r, _) -> add (block 2); rest r w
    | K_exec _ | K_arm _ | K_arm_wrap _ | K_eff_base _ -> add (block 2); w
  and frames k w =
    match k with
    | Base -> w
    | _ ->
      let w = frame k w in
      (* what the frame holds is counted before the frames below, so that the list stays short *)
      go w;
      frames (below k) []
  and below = function
    | Base -> Base
    | K_update (_, _, k) | K_apply (_, k) | K_args (_, _, k) | K_prim (_, _, _, k) | K_switch (_, _, _, _, _, k)
    | K_if_lit (_, _, _, _, k) | K_select (_, _, k) | K_exec k | K_arm k | K_arm_wrap k | K_then (_, k)
    | K_handle (_, k) | K_all (_, _, k) | K_eff_base (_, k) | K_rest (_, k) | K_again (_, _, _, k) -> k
  in
  let r =
    match
      go (value v [ E e ]);
      List.iter (fun t -> go [ T t ]) globals;
      List.iter (fun k -> go [ K k ]) ks
    with
    | () -> Some !bytes
    | exception Over -> None
  in
  thunks := !n;
  r
