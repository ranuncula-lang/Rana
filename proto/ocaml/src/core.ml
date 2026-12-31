(* The resolved core: every name is a local (unique id), a global (key) or a built-in. The checker makes it from the
   desugared items; Opt and Compile read it. *)
type pos = Source.pos

type t =
  | Local of int * pos
  | Global of string * pos
  | Prim of string * pos                       (* built-in (#Num.add) *)
  | Lit of Value.value                         (* Num, Float or Text *)
  | Con of Value.ctor * pos                    (* a constructor as a value (function or constant) *)
  | Lam of int list * t
  | App of t * t list * pos
  | Let of (int * t) list * t                  (* bindings that see each other *)
  (* a handler: arms by operation key; the bool marks an arm whose value is not a computation (wrapped in pure) *)
  | Handle of t * (string * t * bool) list * (t * bool) option * pos
  (* a sum type value applied to its arms: arm i takes the fields of constructor i *)
  | Match of t * t list * pos
  | Hole of hole                               (* filled in once the implementation is chosen *)
  | Perform of string * int                    (* an operation of an effect: a function of n arguments building it *)
  | Unset                                      (* the target of a hole not yet filled in *)

and hole = { mutable target : t }

let new_hole () = { target = Unset }

(* a whole program: definitions (prelude first), the entry, and the code that prints an entry that is not Eff *)
type program = {
  defs : (string * t) list;
  entry : (string * pos) option;
  inspect : string option;
  server : bool; (* the entry is the handler of a server, `Request -> Eff {..} Response` *)
}
