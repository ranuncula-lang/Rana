(* The evaluator. The stack is a list of frames on the heap (Value.k), so the depth of non-tail recursion is limited
   by memory, never by the host's call stack. The functions below call each other in tail position only.

   Arguments are passed as thunks; a value computed once is stored in its thunk and shared (call-by-need). Running
   `Eff` computations happens on the same stack. *)
open Value
open Eval

let no_args = Rt.no_args
let steps = ref 0

let rec lookup e d i = if d = 0 then Array.unsafe_get e.vals i else lookup e.up (d - 1) i
let rec deref t = match t.v with Ind (u, _) -> deref u | _ -> t

let is_num_op = function
  | Num_add | Num_sub | Num_mul | Num_eq_is | Num_lt_is | Num_gt_is | Num_le_is | Num_ge_is | Num_compare -> true
  | _ -> false

let num_op op x y =
  match op with
  | Num_add -> Num.add x y
  | Num_sub -> Num.sub x y
  | Num_mul -> Num.mul x y
  | op ->
    let c = Num.compare x y in
    match op with
    | Num_eq_is -> Rt.bool (c = 0)
    | Num_lt_is -> Rt.bool (c < 0)
    | Num_gt_is -> Rt.bool (c > 0)
    | Num_le_is -> Rt.bool (c <= 0)
    | Num_ge_is -> Rt.bool (c >= 0)
    | _ -> Rt.order c

(* The value of Num2_now, or Blackhole if an operand is not a small integer: the operation then stays lazy, so that what
   is done ahead of need is one machine operation, which ends and cannot fail. Compile makes Num2_now only where the
   operands are evaluated already; the match here is the one that the operation on numbers makes anyway *)
let rec now c e =
  match c with
  | Ref (d, i) -> (deref (lookup e d i)).v
  | Lit t -> t.v
  | Num2_now (op, a, b) -> (
    match now a e with
    | Int _ as x -> ( match now b e with Int _ as y -> num_op op x y | _ -> Blackhole)
    | _ -> Blackhole)
  | _ -> Blackhole

(* a thunk for code in an environment, without evaluating it *)
let delay c e =
  match c with
  | Num2_now _ -> ( match now c e with Blackhole -> { v = Delay (c, e); m = 0 } | v -> { v; m = 0 })
  | Ref (d, i) -> lookup e d i
  | Glob (_, t) | Lit t -> t
  | Lam (n, b) -> { v = Clo (n, b, e, no_args); m = 0 }
  | _ -> { v = Delay (c, e); m = 0 }

(* written without a closure: making and calling one goes through the host in wasmtime *)
let delay_all cs e =
  match cs with
  | [| a |] -> [| delay a e |]
  | [| a; b |] -> let x = delay a e in [| x; delay b e |]
  | [| a; b; c |] -> let x = delay a e in let y = delay b e in [| x; y; delay c e |]
  | _ ->
    let r = Array.make (Array.length cs) Rt.unit_th in
    for i = 0 to Array.length cs - 1 do Array.unsafe_set r i (delay (Array.unsafe_get cs i) e) done;
    r

(* A failure leaves the thunks that were being evaluated evaluable again. *)
let rec fail k e =
  match k with
  | Base -> raise e
  | K_update (t, d, k) -> t.v <- d; fail k e
  | K_apply (_, k) | K_args (_, _, k) | K_prim (_, _, _, k) | K_switch (_, _, _, _, _, k) | K_if_lit (_, _, _, _, k)
  | K_select (_, _, k) | K_exec k | K_arm k | K_arm_wrap k | K_then (_, k) | K_handle (_, k) | K_all (_, _, k)
  | K_eff_base (_, k) | K_rest (_, k) | K_num1 (_, _, _, k) | K_num2 (_, _, k)
  | K_strict (_, _, _, _, _, k) | K_seq (_, _, k) | K_again (_, _, _, k) -> fail k e

let error k code msg = fail k (Diag.Runtime (code, msg))
let internal k msg = error k "R0999" ("internal error: " ^ msg)

(* the frame f on top of k *)
let reparent f k =
  match f with
  | Base -> k
  | K_update (t, d, _) -> K_update (t, d, k)
  | K_apply (a, _) -> K_apply (a, k)
  | K_args (a, e, _) -> K_args (a, e, k)
  | K_prim (p, a, i, _) -> K_prim (p, a, i, k)
  | K_num1 (op, b, e, _) -> K_num1 (op, b, e, k)
  | K_num2 (op, v, _) -> K_num2 (op, v, k)
  | K_strict (p, c, e, a, i, _) -> K_strict (p, c, e, a, i, k)
  | K_seq (c, e, _) -> K_seq (c, e, k)
  | K_rest (r, _) -> K_rest (r, k)
  | K_again (s, l, b, _) -> K_again (s, l, b, k)
  | K_switch (t, n, a, b, e, _) -> K_switch (t, n, a, b, e, k)
  | K_if_lit (v, a, b, e, _) -> K_if_lit (v, a, b, e, k)
  | K_select (a, e, _) -> K_select (a, e, k)
  | K_exec _ -> K_exec k
  | K_arm _ -> K_arm k
  | K_arm_wrap _ -> K_arm_wrap k
  | K_then (f, _) -> K_then (f, k)
  | K_handle (h, _) -> K_handle (h, k)
  | K_all (a, b, _) -> K_all (a, b, k)
  | K_eff_base (b, _) -> K_eff_base (b, k)

let rec put_back frames k = match frames with [] -> k | f :: r -> put_back r (reparent f k)

let below = function
  | Base -> Base
  | K_update (_, _, k) | K_apply (_, k) | K_args (_, _, k) | K_prim (_, _, _, k) | K_switch (_, _, _, _, _, k)
  | K_if_lit (_, _, _, _, k) | K_select (_, _, k) | K_exec k | K_arm k | K_arm_wrap k | K_then (_, k)
  | K_handle (_, k) | K_all (_, _, k) | K_eff_base (_, k) | K_rest (_, k) | K_num1 (_, _, _, k)
  | K_num2 (_, _, k) | K_strict (_, _, _, _, _, k) | K_seq (_, _, k) | K_again (_, _, _, k) -> k

let rec index_of key keys i =
  if i = Array.length keys then -1 else if String.equal keys.(i) key then i else index_of key keys (i + 1)

(* the innermost handler with an arm for key, not looking past the innermost K_eff_base: the handler, the arm, the
   frames up to the handler (the handler first) and the stack below it *)
let find_handler key k =
  let rec go k frames =
    match k with
    | Base | K_eff_base _ -> None
    | K_handle (h, r) ->
      let j = index_of key h.keys 0 in
      if j >= 0 then Some (h, j, k :: frames, r) else go r (k :: frames)
    | _ -> go (below k) (k :: frames)
  in
  go k []

let rec eff_base = function Base -> None | K_eff_base (b, _) -> Some b | k -> eff_base (below k)

let resume_prim = { name = "resume"; parity = 2; strict_args = 0; op = Resume }

(* ---- the memory limit without the help of the host: see Live. A count is made when the program has done as many
   steps since the last one as there were thunks, so that counting takes a bounded part of the time ---- *)
let count_live = ref false
(* For a host that cannot wait, such as JavaScript without a thread to spare: Http.send leaves the machine with what is
   left to do, and the host calls `resume` when it has the response. Nothing of the host's stack is lost, as this
   operation runs only where no built-in is under way, and no thunk is being evaluated *)
exception Waiting of thunk array * k
let waits = ref false

let globals : thunk list ref = ref []
let set_globals table = globals := Hashtbl.fold (fun _ t l -> t :: l) table []
let next_count = ref 0
let counts = ref 0

let min_gap = 0x80000
let last_bytes = ref 0.
let last_steps = ref 0

let check_memory v e k =
  if not !count_live then Rt.check_memory ()
  else if !Rt.max_memory > 0. && (!steps >= !next_count || !steps < !next_count - 0x10000000) then begin
    incr counts;
    match Live.count ~max_bytes:!Rt.max_memory ~globals:!globals (k :: !outer) e v with
    | None -> Rt.out_of_memory ()
    | Some bytes ->
      (* The next count is after as many steps as this one visited thunks, so that counting stays a fixed part of the
         time; but sooner (after a quarter of them at least) if
         the limit would be reached before, going by how fast the heap grew since the last count *)
      let grown = bytes -. !last_bytes and ran = float_of_int (!steps - !last_steps) in
      let until = if grown <= 0. || ran <= 0. then infinity else (!Rt.max_memory -. bytes) /. grown *. ran *. 1.02 in
      let usual = max min_gap !Live.thunks in
      next_count := !steps + (if until < float_of_int usual then max (usual / 4) (int_of_float until) else usual);
      last_bytes := bytes;
      last_steps := !steps
  end

let rec eval c e k =
  incr steps;
  if !steps land 0xffff = 0 then
    match check_memory (Delay (c, e)) e k with () -> eval_code c e k | exception x -> fail k x
  else eval_code c e k

and eval_code c e k =
  match c with
  | Ref (d, i) -> force_k (lookup e d i) k
  | App (f, args) -> (
    (* a function already known (an evaluated global, or a built-in placed by the compiler): no frame for it *)
    match f with
    | Glob (_, { v = (Clo (ar, _, _, have) as fv) }) | Lit { v = (Clo (ar, _, _, have) as fv) } ->
      app_known fv (ar - Array.length have) args e k
    | Glob (_, { v = (Prim (p, have) as fv) }) | Lit { v = (Prim (p, have) as fv) } ->
      app_known fv (p.parity - Array.length have) args e k
    | _ -> eval_code f e (K_args (args, e, k)))
  | Lit t -> ret t.v k
  | Glob (_, t) -> force_k t k
  | Switch (s, tag, n, yes, no) -> eval_code s e (K_switch (tag, n, yes, no, e, k))
  | If_lit (s, l, yes, no) -> eval_code s e (K_if_lit (l, yes, no, e, k))
  | Lam (n, b) -> ret (Clo (n, b, e, no_args)) k
  | Let (rhss, body) ->
    let n = Array.length rhss in
    let vals = Array.make n Rt.unit_th in
    let env = { vals; up = e } in
    for i = 0 to n - 1 do
      vals.(i) <-
        (match rhss.(i) with
        | Ref (0, _) as r -> { v = Delay (r, env); m = 0 } (* refers to the group itself: stays lazy *)
        | c -> delay c env)
    done;
    eval_code body env k
  | Num2 (op, a, b) | Num2_now (op, a, b) -> num_first op a b e k
  | Call_prim (p, codes) -> strict_from p codes e (Array.make (Array.length codes) Rt.unit_th) 0 k
  | Seq (a, b) -> (
    match a with
    | Ref (d, i) -> (
      let t = deref (lookup e d i) in
      match t.v with Delay _ | Later _ | Blackhole -> force_k t (K_seq (b, e, k)) | _ -> eval b e k)
    | _ -> eval a e (K_seq (b, e, k)))
  | Mk_con (info, args) -> ret (Con (info, delay_all args e)) k
  | Mk_handle (comp, keys, fns, wraps, pure, pure_wrap) ->
    let pure = match pure with None -> None | Some c -> Some (delay c e) in
    ret (Io_handle (delay comp e, { keys; fns = delay_all fns e; wraps; pure; pure_wrap })) k
  | Select (s, arms) -> (
    match s with
    | Ref (d, i) -> (
      match (deref (lookup e d i)).v with
      | (Delay _ | Later _ | Blackhole) -> eval_code s e (K_select (arms, e, k))
      | v -> select v arms e k)
    | _ -> eval_code s e (K_select (arms, e, k)))
  | No_match where -> error k "R0001" ("no arm of `case` matched the value (" ^ where ^ ")")
  | Deferred l -> ( match Lazy.force l with c -> eval_code c e k | exception x -> fail k x)

and num_first op a b e k =
  match a with
  | Ref (d, i) -> (
    let t = deref (lookup e d i) in
    match t.v with Delay _ | Later _ | Blackhole -> force_k t (K_num1 (op, b, e, k)) | v -> num_second op v b e k)
  | Lit { v; _ } -> num_second op v b e k
  | _ -> eval a e (K_num1 (op, b, e, k))

and num_second op x b e k =
  match b with
  | Ref (d, i) -> (
    let t = deref (lookup e d i) in
    match t.v with Delay _ | Later _ | Blackhole -> force_k t (K_num2 (op, x, k)) | v -> num_ret op x v k)
  | Lit { v; _ } -> num_ret op x v k
  | _ -> eval b e (K_num2 (op, x, k))

and num_ret op x y k = match num_op op x y with v -> ret v k | exception x -> fail k x

(* the arguments of a built-in from position i, then the call *)
and strict_from p codes e args i k =
  if i >= Array.length args then prim_from p args i k
  else
    let c = Array.unsafe_get codes i in
    if p.strict_args land (1 lsl i) = 0 then begin
      args.(i) <- delay c e;
      strict_from p codes e args (i + 1) k
    end
    else
      match c with
      | Ref _ | Glob _ | Lit _ | Lam _ -> (
        let t = deref (delay c e) in
        args.(i) <- t;
        match t.v with
        | Delay _ | Later _ | Blackhole -> force_k t (K_strict (p, codes, e, args, i, k))
        | _ -> strict_from p codes e args (i + 1) k)
      | _ -> eval c e (K_strict (p, codes, e, args, i, k))

(* m: the arguments the function still takes *)
and app_known f m args e k =
  let n = Array.length args in
  if n <= m then apply_k f (delay_all args e) k
  else
    let now = delay_all (Array.sub args 0 m) e in
    apply_k f now (K_args (Array.sub args m (n - m), e, k))

(* case analysis on a sum type value: the arm of its constructor, applied to the fields *)
and select v arms e k =
  match v with
  | Con (info, fields) -> (
    let n = Array.length fields in
    match arms.(info.tag) with
    | Lam (m, b) when m = n && n > 0 -> eval b { vals = fields; up = e } k
    | arm -> eval arm e (if n > 0 then K_apply (Array.copy fields, k) else k))
  | v -> apply_k v (delay_all arms e) k

and force_k t k =
  match t.v with
  | Ind (u, _) -> force_k u k
  | Delay (c, e) as d -> (
    match k with
    | K_update (u, _, _) ->
      (* tail position: the frame below updates another thunk, so this one gets the same value *)
      t.v <- Ind (u, 0);
      eval c e k
    | _ ->
      t.v <- Blackhole;
      eval c e (K_update (t, d, k)))
  | Later (f, args) as d ->
    let k =
      match k with
      | K_update (u, _, _) -> t.v <- Ind (u, 0); k
      | _ -> t.v <- Blackhole; K_update (t, d, k)
    in
    incr steps;
    if !steps land 0xffff = 0 then
      match check_memory (Tail_apply (Blackhole, args)) nil_env k with
      | () -> call_later f args k
      | exception x -> fail k x
    else call_later f args k
  | Blackhole -> error k "R0004" "the value requires its own result to be computed (infinite loop)"
  | v -> ret v k

and call_later f args k =
  match f.v with Clo _ | Prim _ -> apply_k f.v args k | _ -> force_k f (K_apply (args, k))

and ret v k =
  match k with
  | K_update (t, _, k) -> t.v <- v; ret v k
  | K_args (args, e, k) -> apply_k v (delay_all args e) k
  | K_apply (args, k) -> apply_k v args k
  | K_prim (p, args, i, k) -> prim_from p args (i + 1) k
  | K_num1 (op, b, e, k) -> num_second op v b e k
  | K_num2 (op, x, k) -> num_ret op x v k
  | K_strict (p, codes, e, args, i, k) -> args.(i) <- { v; m = 0 }; strict_from p codes e args (i + 1) k
  | K_seq (b, e, k) -> eval b e k
  | K_rest (r, k) -> step (Go_on (r, v)) k
  | K_again (s, l, add, k) -> do_step s (if add then v :: l else l) k
  | K_select (arms, e, k) -> select v arms e k
  | K_switch (tag, n, yes, no, e, k) -> (
    match v with
    | Con (info, fields) ->
      if info.tag = tag then eval yes (if n = 0 then e else { vals = fields; up = e }) k else eval no e k
    | _ -> error k "R0001" ("`case` expected a value built by a constructor but got " ^ kind v))
  | K_if_lit (l, yes, no, e, k) -> (
    match (v, l) with
    | (Int _ | Rat _), (Int _ | Rat _) -> eval (if Num.equal v l then yes else no) e k
    | Text a, Text b -> eval (if String.equal a b then yes else no) e k
    | Float a, Float b -> eval (if a = b then yes else no) e k
    | _ -> error k "R0001" ("`case` compared " ^ kind v ^ " with a literal"))
  | K_exec k | K_arm k -> exec v k
  | K_arm_wrap k -> eff_ret { v; m = 0 } k
  | Base -> v
  | K_then _ | K_handle _ | K_all _ | K_eff_base _ -> internal k "a value reached a frame of a computation"

and apply_k f args k =
  let given = Array.length args in
  if given = 0 then ret f k
  else
    match f with
    | Clo (ar, body, env, have) ->
      let nh = Array.length have in
      if nh + given < ar then ret (Clo (ar, body, env, Array.append have args)) k
      else if nh + given = ar then
        eval body { vals = (if nh = 0 then args else Array.append have args); up = env } k
      else
        let used = ar - nh in
        eval body
          { vals = Array.append have (Array.sub args 0 used); up = env }
          (K_apply (Array.sub args used (given - used), k))
    | Prim (p, have) ->
      let nh = Array.length have in
      if nh + given < p.parity then ret (Prim (p, Array.append have args)) k
      else if nh + given = p.parity then prim_from p (if nh = 0 then args else Array.append have args) 0 k
      else
        let used = p.parity - nh in
        prim_from p (Array.append have (Array.sub args 0 used)) 0 (K_apply (Array.sub args used (given - used), k))
    | _ -> error k "R0005" "tried to apply arguments to a value that is not a function"

(* evaluate the strict arguments of a built-in from position i, then call it *)
and prim_from p args i k =
  if i >= Array.length args then
    match p.op with
    (* the arguments are values, and nothing here comes back to the machine *)
    | Num_add | Num_sub | Num_mul | Num_eq_is | Num_lt_is | Num_gt_is | Num_le_is | Num_ge_is | Num_compare -> (
      match num_op p.op (deref (Array.unsafe_get args 0)).v (deref (Array.unsafe_get args 1)).v with
      | v -> ret v k
      | exception x -> fail k x)
    | op when !nested < !max_nested -> (
      match caller := k; Prims.call op args with v -> prim_ret v k | exception x -> fail k x)
    | op -> do_step (Call (op, args)) [] k
  else if p.strict_args land (1 lsl i) = 0 then prim_from p args (i + 1) k
  else begin
    let t = deref args.(i) in
    args.(i) <- t;
    match t.v with Delay _ | Later _ | Blackhole -> force_k t (K_prim (p, args, i, k)) | _ -> prim_from p args (i + 1) k
  end

and prim_ret v k =
  match v with
  | Tail_force t -> force_k t k
  | Tail_apply (f, a) -> apply_k f a k
  | Tail_run t -> force_k t (K_exec (K_eff_base (Pure_base, k)))
  | Tail_need (t, r) -> force_k t (K_rest (r, k))
  | Tail_call (f, a, r) -> apply_k f a (K_rest (r, k))
  | v -> ret v k

and step s k =
  if !nested < !max_nested then
    match caller := k; (match s with Call (op, a) -> Prims.call op a | Go_on (r, v) -> Prims.resume r v) with
    | v -> prim_ret v k
    | exception x -> fail k x
  else do_step s [] k

(* in run max_nested: l are the results of the calls the step made when it was done before *)
and do_step s l k =
  calls := l;
  replay := List.rev l;
  caller := k;
  match (match s with Call (op, a) -> Prims.call op (Array.copy a) | Go_on (r, v) -> Prims.resume r v) with
  | v -> prim_ret v k
  | exception Need t -> force_k t (K_again (s, !calls, false, k))
  | exception Need_call (f, a) -> apply_k f a (K_again (s, !calls, true, k))
  | exception x -> fail k x

(* ---- running computations ---- *)
and exec io k =
  incr steps;
  if !steps land 0xffff = 0 then
    match check_memory io nil_env k with () -> exec_io io k | exception x -> fail k x
  else exec_io io k

and exec_io io k =
  match io with
  | Io_pure t -> eff_ret t k
  | Io_then (c, f) -> force_k c (K_exec (K_then (f, k)))
  | Io_handle (c, h) -> force_k c (K_exec (K_handle (h, k)))
  | Io_op (key, args) -> (
    match find_handler key k with
    | Some (h, j, frames, below) -> enter_arm h j args frames below
    | None when key = Prims.http.key -> run_act Prims.http args k
    | None -> error k "R0001" ("the operation `" ^ key ^ "` is not handled (no `handle` for it)"))
  | Io_act (act, args) -> (
    match find_handler act.key k with
    | Some (h, j, frames, below) -> enter_arm h j args frames below
    | None -> run_act act args k)
  | Io_all l -> ( match items l with ts -> next_all ts [] k | exception x -> fail k x)
  | Io_resume (r, v) ->
    if r.used then
      error k "R0009" "`resume` was used twice for the same operation (an operation can be resumed at most once)"
    else begin
      r.used <- true;
      eff_ret v (put_back r.frames k)
    end
  | v -> error k "R0001" ("tried to run " ^ kind v ^ " as a computation (Eff)")

(* call the arm j of a handler with the arguments of the operation and resume *)
and enter_arm h j args frames k =
  let resume = Prim (resume_prim, [| { v = Resumption { frames; used = false }; m = 0 } |]) in
  let args = Array.append args [| { v = resume; m = 0 } |] in
  force_k h.fns.(j) (K_apply (args, if h.wraps.(j) then K_arm_wrap k else K_arm k))

and run_act act args k =
  match eff_base k with
  | None | Some Pure_base -> internal k ("unhandled operation " ^ act.key)
  | Some Stdio_base when not act.stdio ->
    error k "R0010"
      ("Test.run-io: the operation `" ^ act.key ^ "` is not standard input or output (handle it with `handle`)")
  | _ when !waits && act.key = Prims.http.key -> raise (Waiting (args, k))
  | _ -> (
    replay := [];
    match Prims.call act.run args with
    | exception Need t -> force_k t (K_rest (Redo (act, args), K_exec k))
    | exception x -> fail k x
    | v when not act.fails -> eff_ret { v; m = 0 } k
    | Con (c, [| x |]) when c.cname = "Ok" -> eff_ret x k
    | Con (_, [| x |]) -> (
      match find_handler "Fail.fail" k with
      | Some (h, j, frames, below) -> enter_arm h j [| x |] frames below
      | None -> (
        match display (force x) with
        | s -> error k "R0001" ("`" ^ act.key ^ "` failed: " ^ s)
        | exception x -> fail k x))
    | _ -> internal k ("the action " ^ act.key ^ " did not return a Result"))

and next_all todo acc k =
  match todo with
  | [] -> eff_ret { v = Rt.list_of (List.rev acc); m = 0 } k
  | t :: rest -> force_k t (K_exec (K_all (rest, acc, k)))

(* a computation finished with this result *)
and eff_ret t k =
  match k with
  | K_then (f, k) -> force_k f (K_apply ([| t |], K_exec k))
  | K_handle (h, k) -> (
    match h.pure with
    | None -> eff_ret t k
    | Some p -> force_k p (K_apply ([| t |], if h.pure_wrap then K_arm_wrap k else K_arm k)))
  | K_all (todo, acc, k) -> next_all todo (t :: acc) k
  | K_eff_base (_, k) -> force_k t k
  | _ -> internal k "a computation finished at a frame of a value"

(* the state that a run which did not end in an orderly way may have left *)
let reset () = nested := 0; calls := []; replay := []; outer := []; caller := Base

(* go on after Waiting: v is what the operation gives *)
let resume k v = reset (); eff_ret { v; m = 0 } k

let () =
  run_thunk := force_k;
  run_apply := (fun f args -> apply_k f args Base)
