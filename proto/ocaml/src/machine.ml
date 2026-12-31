(* The evaluator. The stack is a list of frames on the heap (Value.k), so the depth of non-tail recursion is limited
   by memory, never by the host's call stack. The functions below call each other in tail position only.

   Arguments are passed as thunks; a value computed once is stored in its thunk and shared (call-by-need). Running
   `Eff` computations happens on the same stack. *)
open Value

let no_args = Rt.no_args
let steps = ref 0

let rec lookup e d i = if d = 0 then Array.unsafe_get e.vals i else lookup e.up (d - 1) i
let rec deref t = match t.v with Ind (u, _) -> deref u | _ -> t

(* a thunk for code in an environment, without evaluating it *)
let delay c e =
  match c with
  | Ref (d, i) -> lookup e d i
  | Glob (_, t) | Lit t -> t
  | Lam (n, b) -> { v = Clo (n, b, e, no_args) }
  | _ -> { v = Delay (c, e) }

let delay_all cs e = Array.map (fun c -> delay c e) cs
let kind = function
  | Int _ | Rat _ -> "a number"
  | Float _ -> "a Float"
  | Text _ -> "a text"
  | Con (c, _) -> "the value `" ^ c.cname ^ "`"
  | Clo _ | Prim _ -> "a function"
  | Io_pure _ | Io_then _ | Io_op _ | Io_act _ | Io_handle _ | Io_resume _ | Io_all _ -> "a computation (Eff)"
  | _ -> "a value"

(* A failure leaves the thunks that were being evaluated evaluable again. *)
let rec fail k e =
  match k with
  | Base -> raise e
  | K_update (t, d, k) -> t.v <- d; fail k e
  | K_apply (_, k) | K_args (_, _, k) | K_prim (_, _, _, k) | K_switch (_, _, _, _, _, k) | K_if_lit (_, _, _, _, k)
  | K_select (_, _, k) | K_exec k | K_arm k | K_arm_wrap k | K_then (_, k) | K_handle (_, k) | K_all (_, _, k)
  | K_eff_base (_, k) -> fail k e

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

let below = function
  | Base -> Base
  | K_update (_, _, k) | K_apply (_, k) | K_args (_, _, k) | K_prim (_, _, _, k) | K_switch (_, _, _, _, _, k)
  | K_if_lit (_, _, _, _, k) | K_select (_, _, k) | K_exec k | K_arm k | K_arm_wrap k | K_then (_, k)
  | K_handle (_, k) | K_all (_, _, k) | K_eff_base (_, k) -> k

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

let resume_prim =
  {
    name = "resume"; parity = 2; strict_args = 0;
    fn = (fun a -> match a.(0).v with Resumption r -> Io_resume (r, a.(1)) | _ -> Diag.internal "resume");
  }

let rec eval c e k =
  incr steps;
  if !steps land 0xffff = 0 then
    match Rt.check_memory () with () -> eval_code c e k | exception x -> fail k x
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
        | Ref (0, _) as r -> { v = Delay (r, env) } (* refers to the group itself: stays lazy *)
        | c -> delay c env)
    done;
    eval_code body env k
  | Mk_con (info, args) -> ret (Con (info, delay_all args e)) k
  | Mk_handle (comp, keys, fns, wraps, pure, pure_wrap) ->
    let pure = match pure with None -> None | Some c -> Some (delay c e) in
    ret (Io_handle (delay comp e, { keys; fns = delay_all fns e; wraps; pure; pure_wrap })) k
  | Select (s, arms) -> (
    match s with
    | Ref (d, i) -> (
      match (deref (lookup e d i)).v with
      | (Delay _ | Blackhole) -> eval_code s e (K_select (arms, e, k))
      | v -> select v arms e k)
    | _ -> eval_code s e (K_select (arms, e, k)))
  | No_match where -> error k "R0001" ("no arm of `case` matched the value (" ^ where ^ ")")
  | Deferred l -> ( match Lazy.force l with c -> eval_code c e k | exception x -> fail k x)

(* m: the arguments the function still takes *)
and app_known f m args e k =
  let n = Array.length args in
  if n <= m then apply_k f (delay_all args e) k
  else
    let now = Array.init m (fun i -> delay args.(i) e) in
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
  | Blackhole -> error k "R0004" "the value requires its own result to be computed (infinite loop)"
  | v -> ret v k

and ret v k =
  match k with
  | K_update (t, _, k) -> t.v <- v; ret v k
  | K_args (args, e, k) -> apply_k v (delay_all args e) k
  | K_apply (args, k) -> apply_k v args k
  | K_prim (p, args, i, k) -> prim_from p args (i + 1) k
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
  | K_arm_wrap k -> eff_ret { v } k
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
    match p.fn args with
    | Tail_force t -> force_k t k
    | Tail_apply (f, a) -> apply_k f a k
    | Tail_run t -> force_k t (K_exec (K_eff_base (Pure_base, k)))
    | v -> ret v k
    | exception x -> fail k x
  else if p.strict_args land (1 lsl i) = 0 then prim_from p args (i + 1) k
  else begin
    let t = deref args.(i) in
    args.(i) <- t;
    match t.v with Delay _ | Blackhole -> force_k t (K_prim (p, args, i, k)) | _ -> prim_from p args (i + 1) k
  end

(* ---- running computations ---- *)
and exec io k =
  incr steps;
  if !steps land 0xffff = 0 then
    match Rt.check_memory () with () -> exec_io io k | exception x -> fail k x
  else exec_io io k

and exec_io io k =
  match io with
  | Io_pure t -> eff_ret t k
  | Io_then (c, f) -> force_k c (K_exec (K_then (f, k)))
  | Io_handle (c, h) -> force_k c (K_exec (K_handle (h, k)))
  | Io_op (key, args) -> (
    match find_handler key k with
    | Some (h, j, frames, below) -> enter_arm h j args frames below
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
      eff_ret v (List.fold_left (fun k f -> reparent f k) k r.frames)
    end
  | v -> error k "R0001" ("tried to run " ^ kind v ^ " as a computation (Eff)")

(* call the arm j of a handler with the arguments of the operation and resume *)
and enter_arm h j args frames k =
  let resume = Prim (resume_prim, [| { v = Resumption { frames; used = false } } |]) in
  let args = Array.append args [| { v = resume } |] in
  force_k h.fns.(j) (K_apply (args, if h.wraps.(j) then K_arm_wrap k else K_arm k))

and run_act act args k =
  match eff_base k with
  | None | Some Pure_base -> internal k ("unhandled operation " ^ act.key)
  | Some Stdio_base when not act.stdio ->
    error k "R0010"
      ("Test.run-io: the operation `" ^ act.key ^ "` is not standard input or output (handle it with `handle`)")
  | _ -> (
    match act.run args with
    | exception x -> fail k x
    | v when not act.fails -> eff_ret { v } k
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
  | [] -> eff_ret { v = Rt.list_of (List.rev acc) } k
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

(* ---- entry points: nested runs, called from built-ins and the driver ---- *)

(* evaluate a thunk to weak head normal form *)
and force t = match t.v with Ind (u, _) -> force u | Delay _ | Blackhole -> force_k t Base | v -> v

(* the elements of a list *)
and items t =
  let rec go acc t = match force t with Con (_, [| h; r |]) -> go (h :: acc) r | _ -> List.rev acc in
  go [] t

(* ---- inspect and display ---- *)
and display = function Text s -> s | v -> inspect v

and inspect v =
  let b = Buffer.create 64 in
  let rec write ~nested v =
    Rt.check_len (Buffer.length b);
    match v with
    | Int _ | Rat _ -> Buffer.add_string b (Num.show v)
    | Text s -> quote b s
    | Regex p -> Buffer.add_string b "#re("; quote b p; Buffer.add_char b ')'
    | Con (c, fs) when c.type_name = "List" ->
      Buffer.add_char b '[';
      let rec go first = function
        | Con (_, [| h; t |]) ->
          if not first then Buffer.add_char b ' ';
          write ~nested:true (force h);
          go false (force t)
        | _ -> ()
      in
      go true v;
      Buffer.add_char b ']'
    | Float f -> Buffer.add_string b (Float_text.show f)
    (* constructors with named fields: #record(C (f value) ...); those of the prelude (short display names) keep the
       positional form *)
    | Con (({ fields = Some names } as c), fs) when Array.length fs > 0 && String.contains c.cname '.' ->
      Buffer.add_string b "#record("; Buffer.add_string b c.cname;
      List.iteri
        (fun i n ->
          Buffer.add_string b " ("; Buffer.add_string b n; Buffer.add_char b ' ';
          write ~nested:false (force fs.(i));
          Buffer.add_char b ')')
        names;
      Buffer.add_char b ')'
    | Con (c, [||]) -> Buffer.add_string b c.cname
    | Con (c, fs) ->
      if nested then Buffer.add_char b '(';
      Buffer.add_string b c.cname;
      Array.iter (fun f -> Buffer.add_char b ' '; write ~nested:true (force f)) fs;
      if nested then Buffer.add_char b ')'
    | v -> Diag.runtime (kind v ^ " has no `inspect`")
  in
  write ~nested:false v;
  Buffer.contents b

and quote b s =
  Buffer.add_char b '"';
  Cp.iter
    (fun c ->
      match c with
      | 0x22 -> Buffer.add_string b "\\\""
      | 0x5c -> Buffer.add_string b "\\\\"
      | 0x0a -> Buffer.add_string b "\\n"
      | 0x09 -> Buffer.add_string b "\\t"
      | 0x0d -> Buffer.add_string b "\\r"
      | _ when c < 0x20 || (c >= 0x7f && c <= 0x9f) -> Buffer.add_string b (Printf.sprintf "\\u{%X}" c)
      | _ -> Cp.add b c)
    s;
  Buffer.add_char b '"'

let apply f args = apply_k f args Base

(* run a computation (an Eff value); the base says which host operations may run *)
let run_eff t base = force_k t (K_exec (K_eff_base (base, Base)))
