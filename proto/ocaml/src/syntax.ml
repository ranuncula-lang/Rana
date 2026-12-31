(* Surface syntax (as written). Desugar lowers it into Fcore. *)
type pos = Source.pos
type numv = NNum of Value.value | NFloat of float

type ty =
  | TName of string * pos                          (* uppercase name, possibly a full name *)
  | TVar of string * pos                           (* lowercase type variable, or a hole _a *)
  | TApp of ty * ty list * pos
  | TArrow of ty * ty * pos
  | TRow of ty list * (string * pos) option * pos  (* {(E1 a) E2 ..r} *)
  | THas of (string * pos) list * pos              (* (has name...) *)

let ty_pos = function
  | TName (_, p) | TVar (_, p) | TApp (_, _, p) | TArrow (_, _, p) | TRow (_, _, p) | THas (_, p) -> p

type pat =
  | PWild of pos
  | PVar of string * pos
  | PNum of numv * pos
  | PStr of string * pos
  | PCon of string * pos * parg list
  | PList of pat list * (string * pos) option * pat list * pos

and parg = APat of pat | AField of string * pos * pat option

let pat_pos = function
  | PWild p | PVar (_, p) | PNum (_, p) | PStr (_, p) | PCon (_, p, _) | PList (_, _, _, p) -> p

type expr =
  | EVar of string * pos
  | ENum of numv * pos
  | EStr of string * pos
  | EInterp of ipart list * pos
  | EApp of expr * expr list * pos
  | ELam of param list * expr * pos
  | EBlock of item list * expr * pos
  | ECase of expr * arm list * pos
  | EDo of stmt list * pos
  | EList of expr list * pos
  | EMap of expr list * pos
  | ERecord of string * pos * (string * pos * expr) list * pos
  | ECopy of string * pos * expr * (string * pos * expr) list * pos
  | ERe of string * pos * pos
  | EAt of expr * ty * pos
  | EExtern of string * string * pos
  | EParen of expr * pos
  | ERange of expr * expr * bool * pos
  | EHandle of expr * harm list * pos
  | EResume of expr * pos

and ipart = IText of string | ICode of expr * pos
and param = QName of string * pos | QWild of pos | QTyped of string * pos * ty | QPat of pat
and arm = { pats : pat list; guard : expr option; body : expr; apos : pos }
and harm = { op : string; op_pos : pos; hpats : pat list; hbody : expr; hpos : pos }

and stmt =
  | SBind of string * pos * expr   (* x <- e *)
  | SLet of string * pos * expr    (* x: e *)
  | SAnn of string * pos * ty      (* x: Type *)
  | SDestr of pat * expr * pos
  | SExpr of expr

and deprec = (string * pos) option
and where = { wv : string; wvpos : pos; names : (string * pos) list }

and proj_entry = { key : string; kpos : pos; value : string; vpos : pos; list : (string * pos) list option }

and item =
  | IValue of string * pos * expr * deprec
  | IAnn of string * pos * ty * where list * deprec
  | IImpl of string * pos * ty * expr
  | IDestr of pat * expr * pos
  | IType of tdef
  | IAlias of string * pos * (string * pos) list * ty * deprec
  | INs of string * pos * item list
  | INsAlias of string * pos * string * pos
  | IProject of proj_entry list * pos
  | IExpr of expr
  | IEffect of edef

and tdef = { tname : string; tpos : pos; params : (string * pos) list; ctors : cdef list; derive : (string * pos) list; tdep : deprec }
and edef = { ename : string; epos : pos; eparams : (string * pos) list; ops : (string * pos * ty) list }
and cdef = { cn : string; cpos : pos; cfields : field list; cstrict : bool list }
and field = FPos of ty | FNamed of string * pos * ty

let expr_pos = function
  | EVar (_, p) | ENum (_, p) | EStr (_, p) | EInterp (_, p) | EApp (_, _, p) | ELam (_, _, p) | EBlock (_, _, p)
  | ECase (_, _, p) | EDo (_, p) | EList (_, p) | EMap (_, p) | ERecord (_, _, _, p) | ECopy (_, _, _, _, p)
  | ERe (_, _, p) | EAt (_, _, p) | EExtern (_, _, p) | EParen (_, p) | ERange (_, _, _, p) | EHandle (_, _, p)
  | EResume (_, p) -> p

let item_pos = function
  | IValue (_, p, _, _) | IAnn (_, p, _, _, _) | IImpl (_, p, _, _) | IDestr (_, _, p) | IAlias (_, p, _, _, _)
  | INs (_, p, _) | INsAlias (_, p, _, _) | IProject (_, p) -> p
  | IType d -> d.tpos
  | IExpr e -> expr_pos e
  | IEffect d -> d.epos

let last_segment n = match String.rindex_opt n '.' with None -> n | Some k -> String.sub n (k + 1) (String.length n - k - 1)
let upper c = c >= 'A' && c <= 'Z'
let upper_start l = (l <> "" && upper l.[0]) || (String.length l > 1 && l.[0] = '_' && upper l.[1])
let is_upper_name n = upper_start (last_segment n)

(* lowercase names start with a-z, `_` (not followed by an uppercase letter) or a non-ASCII character *)
let is_lower_start n =
  n <> ""
  && ((n.[0] >= 'a' && n.[0] <= 'z') || n.[0] >= '\x80' || (n.[0] = '_' && not (String.length n > 1 && upper n.[1])))

let builtin_types =
  [ "Num"; "Float"; "Text"; "Bytes"; "Array"; "Io"; "Regex"; "Seed"; "Map"; "Set"; "Type"; "Bool"; "Maybe"; "Result";
    "List"; "Order"; "Unit"; "Error"; "Run"; "Pair"; "Test"; "Eff"; "Request"; "Response"; "Http"; "Json"; "Url" ]

let rec pat_vars = function
  | PVar (n, p) -> [ (n, p) ]
  | PCon (_, _, args) ->
    List.concat_map
      (function APat q -> pat_vars q | AField (f, fp, None) -> [ (f, fp) ] | AField (_, _, Some q) -> pat_vars q)
      args
  | PList (f, r, b, _) ->
    List.concat_map pat_vars f
    @ (match r with Some (n, p) when n <> "_" -> [ (n, p) ] | _ -> [])
    @ List.concat_map pat_vars b
  | _ -> []
