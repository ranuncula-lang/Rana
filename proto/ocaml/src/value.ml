(* Run-time values, intermediate code and the evaluator's continuations. They refer to each other, so their types
   are defined together. *)

(* a constructor: its display name, its type, its position among the type's constructors, its number of fields *)
type ctor = {
  cname : string;
  type_name : string;
  tag : int;
  arity : int;
  fields : string list option;
  strict : bool list;
}

let any_strict c = List.mem true c.strict

type value =
  | Int of int                       (* an integer that fits in an int, except min_int *)
  | Rat of Big.t * Big.t             (* any other Num: reduced, denominator positive *)
  | Float of float
  | Text of string                   (* UTF-8 *)
  | Regex of string
  | Con of ctor * thunk array        (* fields are thunks *)
  | Clo of int * code * env * thunk array (* parameters, body, environment, arguments already given *)
  | Prim of prim * thunk array       (* a built-in, possibly partially applied *)
  | Resumption of resumption
  | Array of thunk array
  | Bytes of string
  | Tree of tree                     (* Map and Set *)
  | Seed of int64 array
  (* computations of type Eff: building one does nothing *)
  | Io_pure of thunk
  | Io_then of thunk * thunk
  | Io_op of string * thunk array
  | Io_act of action * thunk array
  | Io_handle of thunk * handler
  | Io_resume of resumption * thunk
  | Io_all of thunk
  (* the states of a thunk that has no value yet *)
  | Delay of code * env
  | Ind of thunk * int               (* the same value as another thunk; the number is a mark of strict-deep or 0 *)
  | Blackhole                        (* being evaluated *)
  (* what a built-in returns to continue the machine in tail position *)
  | Tail_force of thunk
  | Tail_apply of value * thunk array
  | Tail_run of thunk
  | Tail_need of thunk * (value -> value) (* evaluate the thunk, then go on with its value *)
  | Tail_call of value * thunk array * (value -> value) (* apply the function, then go on with the result *)

and thunk = { mutable v : value; mutable m : int (* the last count of Live that came by *) }
and env = { vals : thunk array; up : env }

(* a weight-balanced tree; a Set has unit values *)
and tree = Leaf | Node of int * thunk * thunk * tree * tree (* size, key, value, left, right *)

and prim = {
  name : string;
  parity : int;
  strict_args : int; (* bit set of the arguments evaluated before fn is called *)
  op : int; (* not 0 for the operations on Num that Machine does without calling fn *)
  fn : thunk array -> value;
}

(* a host operation of Io. With fails, the result is a Result and `Err e` becomes `Fail.fail e` *)
and action = { key : string; fails : bool; stdio : bool; run : thunk array -> value }

and handler = {
  keys : string array;
  fns : thunk array;
  wraps : bool array;
  pure : thunk option;
  pure_wrap : bool;
}

(* the frames from an operation up to and including its handler, the handler first. Usable once *)
and resumption = { frames : k list; mutable used : bool }

(* Variables are "which frame outward, which slot" *)
and code =
  | Lit of thunk
  | Ref of int * int
  | Glob of string * thunk
  | Lam of int * code
  | Let of code array * code         (* bindings that see each other: a new frame holds them *)
  | App of code * code array
  | Mk_con of ctor * code array
  | Switch of code * int * int * code * code (* scrutinee, tag, fields, match, otherwise *)
  | If_lit of code * value * code * code
  | No_match of string
  | Mk_handle of code * string array * code array * bool array * code option * bool
  | Select of code * code array      (* arm k applied to the fields of constructor k *)
  | Deferred of code Lazy.t          (* a global, compiled when it is first evaluated *)

(* the evaluator's stack: frames on the heap *)
and k =
  | Base
  | K_update of thunk * value * k    (* the thunk, and its Delay to restore after a failure *)
  | K_apply of thunk array * k
  | K_args of code array * env * k
  | K_prim of prim * thunk array * int * k
  | K_fn of (value -> value) * k     (* the rest of a built-in *)
  | K_again of prim * thunk array * value list * bool * k
    (* call a built-in again from its start; the results of its calls so far (reversed), and whether to add this one *)
  | K_switch of int * int * code * code * env * k
  | K_if_lit of value * code * code * env * k
  | K_select of code array * env * k
  | K_exec of k
  | K_arm of k
  | K_arm_wrap of k
  | K_then of thunk * k
  | K_handle of handler * k
  | K_all of thunk list * thunk list * k (* computations left, results so far (reversed) *)
  | K_eff_base of eff_base * k

(* which host operations may run: none (Eff.run), all (the entry), standard input and output (Test.run-io) *)
and eff_base = Pure_base | Io_base | Stdio_base

let done_ v = { v; m = 0 }
let rec nil_env = { vals = [||]; up = nil_env }
