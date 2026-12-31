(* The core syntax that the checker reads. Desugar lowers the surface syntax into it.

   Type expressions are core expressions too: Var "Num", App (Var "List", [a]), App (Var "->", [a; b]), type variables
   Var "a", holes Var "_a". A type annotation is App (Var "#ann", [type]). An effect row is
   App (Var "#row", effs @ [tail]) where the tail is Var "#closed" or a type variable. Names inserted by expansion are
   `#prelude.X` or `#root.A.B.x`; lambda parameters are `%1 %2 ...`. *)
type pos = Source.pos

type e =
  | Var of string * pos
  | Num of Syntax.numv * pos
  | Str of string * pos
  | App of e * e list * pos
  | Lam of e list * e * pos                         (* parameters are %1 %2 ... *)
  | SLam of int * e * pos                           (* a \ inserted by expansion; arguments are #s1 #s2 ... *)
  | Bind of string * e * e * pos                    (* visible in its own right side and in the body *)
  | Sugar of string * (e * bool) list * pos         (* "record" and "copy" *)
  | Case of e * farm list * pos
  | Destr of fpat * e * e * pos
  | LetRec of (string * pos * e option * e) list * e * pos
  | At of e * e * pos                               (* name @Type *)
  | Handle of e * fharm list * pos

(* fop = "pure": a lambda of one parameter; otherwise a lambda of the operation's arguments and `#resume` *)
and fharm = { fop : string; fop_pos : pos; ffn : e }

and fpat =
  | FWild of pos
  | FVar of string * pos
  | FLit of e
  | FCon of string * pos * fparg list
  | FList of fpat list * (string * pos) option * fpat list * pos

and fparg = FAPat of fpat | FAField of string * pos * fpat option
and farm = { fpats : fpat list; fguard : e option; fbody : e; fpos : pos }

let pos = function
  | Var (_, p) | Num (_, p) | Str (_, p) | App (_, _, p) | Lam (_, _, p) | SLam (_, _, p) | Bind (_, _, _, p)
  | Sugar (_, _, p) | Case (_, _, p) | Destr (_, _, _, p) | LetRec (_, _, p) | At (_, _, p) | Handle (_, _, p) -> p

let pat_pos = function
  | FWild p | FVar (_, p) | FCon (_, p, _) | FList (_, _, _, p) -> p
  | FLit e -> pos e

let ann t = let p = pos t in App (Var ("#ann", p), [ t ], p)
let is_ann = function App (Var ("#ann", _), [ _ ], _) -> true | _ -> false

let rec pat_var_names = function
  | FVar (n, _) -> [ n ]
  | FCon (_, _, args) ->
    List.concat_map
      (function
        | FAPat q -> pat_var_names q | FAField (f, _, None) -> [ f ] | FAField (_, _, Some q) -> pat_var_names q)
      args
  | FList (f, r, b, _) ->
    List.concat_map pat_var_names f @ (match r with Some (n, _) -> [ n ] | None -> []) @ List.concat_map pat_var_names b
  | _ -> []
