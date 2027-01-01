(* Core to intermediate code: variables become (frame, slot) references. Each global is simplified and compiled when it
   is first evaluated (most of the prelude is never used by a program). *)
module V = Value
module M = Map.Make (Int)
module S = Set.Make (Int)

(* where a variable lives: frame level and slot *)
type scope = {
  level : int;
  vars : (int * int) M.t;
  known : S.t; (* the variables that have a value whenever this code runs *)
}

let top = { level = 0; vars = M.empty; known = S.empty }

let frame sc ids =
  let level = sc.level + 1 in
  { sc with level; vars = snd (List.fold_left (fun (i, m) id -> (i + 1, M.add id (level, i) m)) (0, sc.vars) ids) }

let no_args : V.thunk array = [||]
let prim name parity op : V.prim = { name; parity; strict_args = 0; op }

let perform_value key arity =
  if arity = 0 then V.Io_op (key, no_args) else V.Prim (prim key arity (Perform key), no_args)

let ctor_value (info : V.ctor) =
  if info.arity = 0 then V.Con (info, no_args)
  else V.Prim (prim info.cname info.arity (Make info), no_args)

(* Which variables have a value once c has one: those that c itself evaluates on every way to its value. Only the
   scrutinee of a match and arguments evaluated before a call are followed, to a small depth *)
let rec demands depth (c : Core.t) =
  if depth = 0 then S.empty
  else
    match c with
    | Local (i, _) -> S.singleton i
    | App (Prim (name, _), args, _) -> (
      match Prims.value name with
      | Prim ({ op = Strict; _ }, _) when List.length args = 2 ->
        List.fold_left (fun s a -> S.union s (demands (depth - 1) a)) S.empty args
      | Prim (p, _) when p.parity = List.length args ->
        let add (i, s) a = (i + 1, if p.strict_args land (1 lsl i) = 0 then s else S.union s (demands (depth - 1) a)) in
        snd (List.fold_left add (0, S.empty) args)
      | _ -> S.empty)
    | App ((Local _ as f), _, _) | Match (f, _, _) -> demands (depth - 1) f
    | Let (_, b) -> demands (depth - 1) b
    | _ -> S.empty

let after sc c = { sc with known = S.union sc.known (demands 8 c) }

(* whether code is a number that is there already, or an operation that `Machine.now` can do *)
let ready (c : V.code) = match c with Lit { v = Int _; _ } | Num2_now _ -> true | _ -> false

(* whether name is a built-in that evaluates arguments before it is called, and args are all of them *)
let full name args =
  match Prims.value name with
  | Prim (p, _) -> p.parity = List.length args && (p.strict_args <> 0 || p.op = Strict)
  | _ -> false

(* the globals named keys; body gives the simplified code of one *)
let translate keys body : (string, V.thunk) Hashtbl.t =
  let globals = Hashtbl.create 4096 in
  let array f l = Array.of_list (List.map f l) in
  let rec expr (c : Core.t) sc : V.code =
    match c with
    | Local (id, p) -> (
      match M.find_opt id sc.vars with
      | Some (l, i) -> Ref (sc.level - l, i)
      | None -> Diag.internal ("unbound local at " ^ Source.show_pos p))
    | Global (name, _) -> (
      match Hashtbl.find_opt globals name with
      | Some t -> Glob (name, t)
      | None -> Diag.internal ("no global " ^ name))
    | Prim (name, _) ->
      Lit (V.done_ (Prims.value name))
    | Lit v -> Lit (V.done_ v)
    | Con (info, _) -> Lit (V.done_ (ctor_value info))
    | App (Con (info, _), args, _) when List.length args = info.arity ->
      Mk_con (info, array (fun a -> expr a sc) args)
    | App (Prim (name, _), args, _) when full name args -> built_in name args sc
    | App (f, args, _) -> App (expr f sc, array (fun a -> expr a sc) args)
    | Lam (params, body) -> Lam (List.length params, expr body (frame sc params))
    | Let (binds, body) ->
      let sc2 = frame sc (List.map fst binds) in
      let code = List.map (fun (_, r) -> expr r sc2) binds in
      let add known (i, _) = function V.Num2_now _ -> S.add i known | _ -> known in
      Let (Array.of_list code, expr body { sc2 with known = List.fold_left2 add sc.known binds code })
    | Handle (comp, ops, pure, _) ->
      Mk_handle
        ( expr comp sc,
          array (fun (k, _, _) -> k) ops,
          array (fun (_, f, _) -> expr f sc) ops,
          array (fun (_, _, w) -> w) ops,
          Option.map (fun (f, _) -> expr f sc) pure,
          match pure with Some (_, w) -> w | None -> false )
    | Match (scrut, arms, _) ->
      (* an arm shared by Opt between several constructors is translated once *)
      let seen = ref [] in
      let inner = after sc scrut in
      let arm a =
        match List.assq_opt a !seen with
        | Some code -> code
        | None -> let code = expr a inner in seen := (a, code) :: !seen; code
      in
      let scrut = expr scrut sc in
      Select (scrut, array arm arms)
    | Hole { target = Unset } | Unset -> Diag.internal "unresolved implementation"
    | Hole h -> expr h.target sc
    | Perform (key, arity) -> Lit (V.done_ (perform_value key arity))
  and built_in name args sc =
    match (Prims.value name, args) with
    | Prim ({ op = Strict; _ }, _), [ a; b ] -> Seq (expr a sc, expr b (after sc a))
    | Prim (p, _), [ a; b ] when Machine.is_num_op p.op ->
      let x = expr a sc and y = expr b (after sc a) in
      let there (c : Core.t) code =
        ready code || match c with Local (i, _) -> S.mem i sc.known | _ -> false
      in
      if there a x && there b y then Num2_now (p.op, x, y) else Num2 (p.op, x, y)
    | Prim (p, _), _ ->
      (* each argument is made or evaluated in turn, so the later ones know what the earlier ones have evaluated *)
      let add (i, sc, l) a =
        (i + 1, (if p.strict_args land (1 lsl i) = 0 then sc else after sc a), expr a sc :: l)
      in
      let _, _, codes = List.fold_left add (0, sc, []) args in
      Call_prim (p, Array.of_list (List.rev codes))
    | _ -> Diag.internal name
  in
  List.iter (fun k -> Hashtbl.replace globals k (V.done_ V.Blackhole)) keys;
  List.iter (fun k -> (Hashtbl.find globals k).V.v <- Delay (Deferred (lazy (expr (body k) top)), V.nil_env)) keys;
  globals

(* the globals of a program *)
let run (prog : Core.program) last_id =
  let opt = Opt.create prog last_id in
  translate (List.map fst prog.defs) (Opt.optimize opt)
