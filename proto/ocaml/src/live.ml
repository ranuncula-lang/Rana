(* The size of what the evaluator can still reach, in bytes as the WASM versions lay it out: for hosts that do not tell
   how much of the heap is used. Each thunk carries the number of the last count, so a shared one is counted once. A
   value or an environment shared by several thunks is counted for each (but not what is in it), and what built-ins
   hold in OCaml variables is not seen.

   The count runs when the heap is large, and the collector of wasmtime copies all of it, so the count allocates next to
   nothing: it walks by recursion, and only what lies deeper than max_depth goes to a list. *)
open Value

exception Over

let epoch = ref 0
let thunks = ref 0
let words = ref 0 (* counted so far, of 4 bytes: an int has 31 bits in WASM *)
let limit = ref 0
let max_depth = 100
let pending : thunk list ref = ref []

let add n =
  words := !words + n;
  if !words > !limit then raise_notrace Over

(* a block of n fields in the GC heap (with header, length and tag), and a text *)
let block n = 5 + n
let text s = 6 + (String.length s / 4)

let rec thunk d t =
  if t.m <> !epoch then
    if d >= max_depth then pending := t :: !pending
    else begin
      t.m <- !epoch;
      incr thunks;
      add (block 2);
      value (d + 1) t.v
    end

and arr d a =
  add (block (Array.length a));
  for i = 0 to Array.length a - 1 do thunk d a.(i) done

and env d e =
  if Array.length e.vals > 0 then begin
    add (block 2);
    arr d e.vals;
    env d e.up
  end

and value d v =
  match v with
  | Int _ | Blackhole -> ()
  | Rat (a, b) -> add (block 2 + block (Array.length a.m) + block (Array.length b.m))
  | Float _ -> add 6
  | Text s | Regex s | Bytes s -> add (text s)
  | Con (_, a) -> add (block 2); if Array.length a > 0 then arr d a
  | Clo (_, _, e, a) -> add (block 4); arr d a; env d e
  | Prim (_, a) | Io_op (_, a) | Io_act (_, a) -> add (block 2); arr d a
  | Array a -> arr d a
  | Seed _ -> add 30
  | Tree t -> tree d t
  | Delay (_, e) -> add (block 2); env d e
  | Later (f, a) -> add (block 2); thunk d f; arr d a
  | Ind (t, _) | Io_pure t | Io_all t | Tail_force t | Tail_run t -> add (block 2); thunk d t
  | Tail_need (t, r) -> thunk d t; rest d r
  | Io_then (a, b) -> add (block 2); thunk d a; thunk d b
  | Io_handle (t, h) -> add (block 7); thunk d t; arr d h.fns
  | Resumption r -> List.iter (frame d) r.frames
  | Io_resume (r, t) -> thunk d t; List.iter (frame d) r.frames
  | Tail_apply (v, a) -> value d v; arr d a
  | Tail_call (v, a, r) -> value d v; arr d a; rest d r

and list d = function [] -> () | t :: l -> add (block 2); thunk d t; list d l
and texts = function [] -> () | s :: l -> add (block 2 + text s); texts l

and rest d r =
  add (block 4);
  match r with
  | Items (l, _, a) -> list d l; arr d a
  | Join (t, l) -> thunk d t; texts l
  | Join_item (t, l, u) -> thunk d t; thunk d u; texts l
  | Join_end l -> texts l
  | Filter (t, _) -> thunk d t
  | Filter_item (a, _, b, c) | Fold_fn (a, b, c) -> thunk d a; thunk d b; thunk d c
  | Fold (a, b) | Fold_item (a, b) -> thunk d a; thunk d b
  | Length _ -> ()
  | Reverse v -> value d v
  | Redo (_, a) -> arr d a

(* the nodes of a tree already counted in this count, by their key, are passed over *)
and tree d t =
  match t with
  | Leaf -> ()
  | Node (_, k, _, _, _) when k.m = !epoch -> ()
  | Node (_, k, v, l, r) -> add (block 5); tree d l; tree d r; thunk d k; thunk d v

and frame d f =
  match f with
  | Base -> ()
  | K_update (t, v, _) -> add (block 3); thunk d t; value d v
  | K_apply (a, _) -> add (block 2); arr d a
  | K_args (_, e, _) | K_select (_, e, _) -> add (block 3); env d e
  | K_prim (_, a, _, _) -> add (block 4); arr d a
  | K_again (s, l, _, _) ->
    add (block 5);
    (match s with Call (_, a) -> arr d a | Go_on (r, v) -> value d v; rest d r);
    List.iter (value d) l
  | K_switch (_, _, _, _, e, _) | K_if_lit (_, _, _, e, _) -> add (block 6); env d e
  | K_then (t, _) -> add (block 2); thunk d t
  | K_handle (h, _) -> add (block 7); arr d h.fns
  | K_all (a, b, _) -> list d a; list d b
  | K_num1 (_, _, e, _) | K_seq (_, e, _) -> add (block 4); env d e
  | K_num2 (_, v, _) -> add (block 3); value d v
  | K_strict (_, _, e, a, _, _) -> add (block 6); arr d a; env d e
  | K_rest (r, _) -> add (block 2); rest d r
  | K_exec _ | K_arm _ | K_arm_wrap _ | K_eff_base _ -> add (block 2)

let rec drain () =
  match !pending with
  | [] -> ()
  | t :: l -> pending := l; thunk 0 t; drain ()

let below = function
  | Base -> Base
  | K_update (_, _, k) | K_apply (_, k) | K_args (_, _, k) | K_prim (_, _, _, k) | K_switch (_, _, _, _, _, k)
  | K_if_lit (_, _, _, _, k) | K_select (_, _, k) | K_exec k | K_arm k | K_arm_wrap k | K_then (_, k)
  | K_handle (_, k) | K_all (_, _, k) | K_eff_base (_, k) | K_rest (_, k) | K_num1 (_, _, _, k) | K_num2 (_, _, k)
  | K_strict (_, _, _, _, _, k) | K_seq (_, _, k) | K_again (_, _, _, k) -> k

let rec frames = function Base -> () | k -> frame 0 k; drain (); frames (below k)

(* the bytes, or None if they are more than max_bytes *)
let count ~max_bytes ~globals ks e v =
  incr epoch;
  thunks := 0;
  words := 0;
  limit := int_of_float (Float.min (max_bytes /. 4.) 1e9);
  let r =
    match
      value 0 v;
      env 0 e;
      drain ();
      List.iter (fun t -> thunk 0 t; drain ()) globals;
      List.iter frames ks
    with
    | () -> Some (4. *. float_of_int !words)
    | exception Over -> None
  in
  pending := [];
  r
