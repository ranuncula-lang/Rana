(* Evaluation asked for by OCaml code: the built-ins and the driver. The machine itself is in Machine, which calls the
   built-ins directly; they reach it through the two hooks here, only for a thunk that has no value yet. *)
open Value

let run_thunk : (thunk -> k -> value) ref = ref (fun _ _ -> assert false)
let run_apply : (value -> thunk array -> value) ref = ref (fun _ _ -> assert false)
let caller : k ref = ref Base            (* the stack of this run when it called a built-in *)
let outer : k list ref = ref []          (* the stacks of the runs around this one *)

let kind = function
  | Int _ | Rat _ -> "a number"
  | Float _ -> "a Float"
  | Text _ -> "a text"
  | Con (c, _) -> "the value `" ^ c.cname ^ "`"
  | Clo _ | Prim _ -> "a function"
  | Io_pure _ | Io_then _ | Io_op _ | Io_act _ | Io_handle _ | Io_resume _ | Io_all _ -> "a computation (Eff)"
  | _ -> "a value"

(* ---- evaluation asked for by a built-in ----
   A built-in written as a plain function evaluates a thunk with `force`, which runs the machine inside the built-in
   and so uses the host's stack. The number of such runs inside each other is limited: in run number max_nested + 1
   a built-in that needs yet another one gives up (Too_deep), which takes that run back to its start; the built-in
   in run max_nested that had asked for it is left (Need), the thunk is evaluated on the heap by the machine that had
   called the built-in, and the built-in is called again from its start (K_again). Thunks keep their values, and the
   results of the functions it had called are kept in order (calls). *)
exception Too_deep
exception Need of thunk
exception Need_call of value * thunk array

let max_nested = ref (if Sys.int_size > 32 then 2000 else 100)
let nested = ref 0
let calls : value list ref = ref []      (* results of calls by the built-in of run max_nested, reversed *)
let replay : value list ref = ref []     (* those still to be given again *)

(* evaluate a thunk to weak head normal form *)
let rec force t =
  match t.v with
  | Ind (u, _) -> force u
  | Delay _ | Later _ | Blackhole -> (
    let n = !nested in
    if n > !max_nested then raise Too_deep;
    nested := n + 1;
    let o = !outer and c = !caller in
    outer := c :: o;
    match !run_thunk t Base with
    | v -> nested := n; outer := o; caller := c; v
    | exception x -> nested := n; outer := o; caller := c; raise (if x == Too_deep && n = !max_nested then Need t else x))
  | v -> v

let apply f args =
  let n = !nested in
  if n < !max_nested then begin
    nested := n + 1;
    match !run_apply f args with v -> nested := n; v | exception x -> nested := n; raise x
  end
  else if n > !max_nested then raise Too_deep
  else
    match !replay with
    | v :: l -> replay := l; v
    | [] -> (
      nested := n + 1;
      match !run_apply f args with
      | v -> nested := n; calls := v :: !calls; v
      | exception x -> nested := n; raise (if x == Too_deep then Need_call (f, args) else x))

(* the elements of a list *)
let items t =
  let rec go acc t = match force t with Con (_, [| h; r |]) -> go (h :: acc) r | _ -> List.rev acc in
  go [] t

(* ---- inspect and display ---- *)
let rec display = function Text s -> s | v -> inspect v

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

(* run a computation (an Eff value); the base says which host operations may run *)
let run_eff t base =
  let n = !nested and c = !calls and r = !replay in
  let back () = nested := n; calls := c; replay := r in
  nested := 0;
  match !run_thunk t (K_exec (K_eff_base (base, Base))) with v -> back (); v | exception x -> back (); raise x
