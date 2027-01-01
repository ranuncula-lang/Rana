(* Core to intermediate code: variables become (frame, slot) references. Each global is simplified and compiled when it
   is first evaluated (most of the prelude is never used by a program). *)
module V = Value
module M = Map.Make (Int)

(* where a variable lives: frame level and slot *)
type scope = { level : int; vars : (int * int) M.t }

let top = { level = 0; vars = M.empty }

let frame sc ids =
  let level = sc.level + 1 in
  { level; vars = snd (List.fold_left (fun (i, m) id -> (i + 1, M.add id (level, i) m)) (0, sc.vars) ids) }

let no_args : V.thunk array = [||]
let prim name parity fn : V.prim = { name; parity; strict_args = 0; op = 0; fn }

let perform_value key arity =
  if arity = 0 then V.Io_op (key, no_args) else V.Prim (prim key arity (fun a -> Io_op (key, a)), no_args)

let ctor_value (info : V.ctor) =
  if info.arity = 0 then V.Con (info, no_args)
  else V.Prim (prim info.cname info.arity (fun a -> Con (info, a)), no_args)

(* the globals of a program, and the built-ins by name *)
let run (prog : Core.program) last_id (prims : string -> V.prim) : (string, V.thunk) Hashtbl.t =
  let opt = Opt.create prog last_id in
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
      let pd = prims name in
      Lit (V.done_ (if pd.parity = 0 then pd.fn no_args else V.Prim (pd, no_args)))
    | Lit v -> Lit (V.done_ v)
    | Con (info, _) -> Lit (V.done_ (ctor_value info))
    | App (Con (info, _), args, _) when List.length args = info.arity ->
      Mk_con (info, array (fun a -> expr a sc) args)
    | App (f, args, _) -> App (expr f sc, array (fun a -> expr a sc) args)
    | Lam (params, body) -> Lam (List.length params, expr body (frame sc params))
    | Let (binds, body) ->
      let sc2 = frame sc (List.map fst binds) in
      Let (array (fun (_, r) -> expr r sc2) binds, expr body sc2)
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
      let arm a =
        match List.assq_opt a !seen with
        | Some code -> code
        | None -> let code = expr a sc in seen := (a, code) :: !seen; code
      in
      let scrut = expr scrut sc in
      Select (scrut, array arm arms)
    | Hole { target = Unset } | Unset -> Diag.internal "unresolved implementation"
    | Hole h -> expr h.target sc
    | Perform (key, arity) -> Lit (V.done_ (perform_value key arity))
  in
  List.iter (fun (k, _) -> Hashtbl.replace globals k (V.done_ V.Blackhole)) prog.defs;
  List.iter
    (fun (k, _) ->
      (Hashtbl.find globals k).V.v <- Delay (Deferred (lazy (expr (Opt.optimize opt k) top)), V.nil_env))
    prog.defs;
  globals
