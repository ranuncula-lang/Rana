(* The checked and simplified program of `rana bundle`, as bytes: the native version writes them and the program for
   Workers (workers/main.ml), which has neither the checker nor the prelude, reads them.

   The format is that of Marshal, which the two share although their ints differ (63 and 31 bits, and big integers have
   other digits): numbers that could differ are written apart, as bytes. It is only for the two halves of one build:
   Bundle_id.text, made from the sources of the types below, tells them apart. *)
type number = { place : Core.hole; negative : bool; num : string; den : string }

type extern = {
  key : string;
  file : string; (* the module, by its name in the Worker *)
  info : Wasm_host.info;
  shown : string;
  what : string;
  fname : string;
  args : Extern.xty list;
  ret : Extern.xty;
  io : bool;
}

type t = {
  defs : (string * Core.t) list;
  entry : string;
  ctors : (string * Value.ctor) list;
  numbers : number list;
  externs : extern list;
}

let pos : Core.pos = { src = { name = ""; cps = [||]; starts = [||] }; off = 0 }

(* file_of gives the name of a module's file in the Worker *)
let write (l : Driver.loaded) file_of =
  let entry = match l.program.entry with Some (key, _) -> key | None -> Diag.internal "no entry" in
  let opt = Opt.create l.program l.last_id in
  let defined = Hashtbl.create 4096 in
  List.iter (fun (k, _) -> Hashtbl.replace defined k ()) l.program.defs;
  let numbers = ref [] and seen = Hashtbl.create 256 and todo = Queue.create () in
  (* the nodes without parts are shared, which makes the result smaller *)
  let leaves : (Core.t, Core.t) Hashtbl.t = Hashtbl.create 1024 in
  let leaf c = match Hashtbl.find_opt leaves c with Some c -> c | None -> Hashtbl.replace leaves c c; c in
  let global k = if not (Hashtbl.mem seen k) then begin Hashtbl.replace seen k (); Queue.push k todo end in
  let rec code (c : Core.t) : Core.t =
    match c with
    | Local (i, _) -> leaf (Local (i, pos))
    | Global (k, _) ->
      if not (Hashtbl.mem defined k) then Diag.internal ("no global " ^ k);
      global k;
      leaf (Global (k, pos))
    | Prim (n, _) -> leaf (Prim (n, pos))
    | Con (i, _) -> Con (i, pos)
    | Lit ((Int _ | Rat _) as n) -> (
      match n with
      | Int i when abs i < 0x20000000 -> c
      | _ ->
        let place = Core.new_hole () in
        let top = Num.num n in
        numbers :=
          { place; negative = Big.signum top < 0; num = Big.to_bytes_le top; den = Big.to_bytes_le (Num.den n) } :: !numbers;
        Hole place)
    | Lit (Float _ | Text _ | Regex _ | Bytes _) | Perform _ -> c
    | Lit _ -> Diag.internal "a literal that cannot be written"
    | Match (s, arms, _) ->
      (* arms that several constructors share stay shared *)
      let made = ref [] in
      let arm a =
        match List.assq_opt a !made with
        | Some b -> b
        | None -> let b = code a in made := (a, b) :: !made; b
      in
      let s = code s in
      Match (s, List.map arm arms, pos)
    | Hole { target = Unset } | Unset -> Diag.internal "unresolved implementation"
    | Hole h -> code h.target
    | Lam _ | Let _ -> Opt.map code c
    | App (f, l, _) -> let f = code f in App (f, List.map code l, pos)
    | Handle _ -> ( match Opt.map code c with Handle (c, ops, pure, _) -> Handle (c, ops, pure, pos) | c -> c)
  in
  global entry;
  let defs = ref [] in
  while not (Queue.is_empty todo) do
    let k = Queue.pop todo in
    defs := (k, code (Opt.optimize opt k)) :: !defs
  done;
  let externs =
    Hashtbl.fold
      (fun key (x : Extern.spec) l ->
        { key; file = file_of x; info = x.m.info; shown = x.shown; what = x.what; fname = x.fname; args = x.args; ret = x.ret; io = x.io } :: l)
      Extern.specs []
  in
  Bundle_id.text ^ Marshal.to_string { defs = !defs; entry; ctors = l.ctors; numbers = !numbers; externs } [ Compat_32 ]

(* the handler of the program; instances gives what makes instances of the module with this name *)
let read bytes instances =
  let n = String.length Bundle_id.text in
  if not (String.starts_with ~prefix:Bundle_id.text bytes) then failwith "the bundle was made by another version of Rana";
  let b : t = Marshal.from_string bytes n in
  List.iter
    (fun { place; negative; num; den } ->
      let num = Big.of_bytes_le num in
      place.target <- Lit (Num.make (if negative then Big.neg num else num) (Big.of_bytes_le den)))
    b.numbers;
  let modules = Hashtbl.create 4 in
  List.iter
    (fun x ->
      let m =
        match Hashtbl.find_opt modules x.file with
        | Some m -> m
        | None -> let m = Wasm_host.make x.info (instances x.file) in Hashtbl.replace modules x.file m; m
      in
      Hashtbl.replace Extern.specs x.key
        { m; shown = x.shown; what = x.what; fname = x.fname; args = x.args; ret = x.ret; io = x.io })
    b.externs;
  Rt.set_ctors b.ctors;
  let bodies = Hashtbl.create 1024 in
  List.iter (fun (k, c) -> Hashtbl.replace bodies k c) b.defs;
  let globals = Compile.translate (List.map fst b.defs) (Hashtbl.find bodies) in
  Machine.set_globals globals;
  Hashtbl.find globals b.entry
