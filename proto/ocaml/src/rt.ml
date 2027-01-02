(* State shared by the built-ins of the running program: the prelude's constructors, standard input and output, the
   program's arguments and the memory limit. One program runs at a time. *)
open Value

let recursion_limit = "the call stack overflowed (recursion is too deep)"

(* Io.exit: leaves the program with this exit code *)
exception Exit_code of int

(* a write to standard output or standard error that failed: the stream and the reason *)
exception Output_failed of string * string

(* a Fail left at the entry *)
exception Entry_failed of string

let ctors : (string, ctor) Hashtbl.t = Hashtbl.create 64
let out : (string -> unit) ref = ref print_string
let err : (string -> unit) ref = ref prerr_string
let read_line : (unit -> string option) ref = ref (fun () -> None) (* with its line feed *)
let read_all : (unit -> string) ref = ref (fun () -> "")
let args : string list ref = ref []

(* standard input from a text *)
let set_input input =
  let pos = ref 0 in
  let upto stop = let s = String.sub input !pos (stop - !pos) in pos := stop; s in
  let n = String.length input in
  read_line :=
    (fun () ->
      if !pos >= n then None
      else Some (upto (match String.index_from_opt input !pos '\n' with Some e -> e + 1 | None -> n)));
  read_all := (fun () -> upto n)

let ctor n =
  match Hashtbl.find_opt ctors n with Some c -> c | None -> Diag.internal ("the prelude does not define " ^ n)

let no_args : thunk array = [||]
let dummy = { cname = ""; type_name = ""; tag = 0; arity = 0; fields = None; strict = [] }
let unit = ref (Con (dummy, no_args))
let true_ = ref !unit
let false_ = ref !unit
let nil = ref !unit
let none = ref !unit
let orders = Array.make 3 !unit
let cons_c = ref dummy
let some_c = ref dummy
let pair_c = ref dummy
let ok_c = ref dummy
let err_c = ref dummy
let unit_th = { v = !unit; m = 0 }

let set_ctors l =
  Hashtbl.reset ctors;
  List.iter (fun (n, c) -> Hashtbl.replace ctors n c) l;
  let const n = Con (ctor n, no_args) in
  unit := const "Unit"; true_ := const "True"; false_ := const "False"; nil := const "Nil"; none := const "None";
  List.iteri (fun i n -> orders.(i) <- const n) [ "Lt"; "Eq"; "Gt" ];
  cons_c := ctor "Cons"; some_c := ctor "Some"; pair_c := ctor "Pair"; ok_c := ctor "Ok"; err_c := ctor "Err";
  unit_th.v <- !unit

let bool b = if b then !true_ else !false_
let order c = orders.(if c < 0 then 0 else if c > 0 then 2 else 1)
let cons h t = Con (!cons_c, [| h; t |])
let some t = Con (!some_c, [| t |])
let some_v v = some { v; m = 0 }
let pair a b = Con (!pair_c, [| a; b |])
let ok v = Con (!ok_c, [| { v; m = 0 } |])
let err_v v = Con (!err_c, [| { v; m = 0 } |])
let con n vs = Con (ctor n, Array.of_list (List.map done_ vs))
let io_error msg = con "IoError" [ Text msg ]
let maybe_text = function None -> !none | Some s -> some_v (Text s)
let list_of ths = List.fold_left (fun t h -> cons h { v = t; m = 0 }) !nil (List.rev ths)
let list vs = List.fold_left (fun t v -> cons { v; m = 0 } { v = t; m = 0 }) !nil (List.rev vs)
let texts l = list (List.map (fun s -> Text s) l)

(* ---- the memory limit in bytes (reference "Recursion depth"); 0 for none ---- *)
let max_memory = ref 0.
let out_of_memory () = Diag.runtime_code "R0001" "out of memory"

(* a value of about this many bytes, about to be made at once *)
let check_alloc bytes = if !max_memory > 0. && bytes > !max_memory then out_of_memory ()
let check_len n = check_alloc (float_of_int n)
let word = float_of_int (Sys.word_size / 8)
let recheck_at = ref 0.

(* the WASM versions have no Gc statistics. Where the host tells the size of the heap, this gives it in bytes, with
   the garbage or, more slowly, after a collection *)
let host_heap : (collect:bool -> float) option ref = ref None
let host_limit = ref infinity (* where the host itself would give up *)

(* Called every 65536 steps. The heap holds garbage too, so the live size is found by a collection; the next one is
   not made before the program has allocated enough to reach the limit. *)
let check_memory () =
  match !host_heap with
  | Some used ->
    let limit = Float.min (if !max_memory > 0. then !max_memory else infinity) !host_limit in
    if limit < infinity then begin
      let n = used ~collect:false in
      if n > limit && n > !recheck_at then begin
        let live = used ~collect:true in
        if live > limit then out_of_memory ();
        recheck_at := live +. ((limit -. live) /. 2.) +. (limit /. 4.)
      end
    end
  | None ->
  if !max_memory > 0. && float_of_int (Gc.quick_stat ()).heap_words *. word > !max_memory then begin
    let allocated = Gc.minor_words () *. word in
    if allocated > !recheck_at then begin
      (* Gc.stat makes a full collection itself *)
      let live = float_of_int (Gc.stat ()).live_words *. word in
      if live > !max_memory then out_of_memory ();
      (* not too soon: near the limit the collections would follow each other *)
      recheck_at := allocated +. Float.max (!max_memory -. live) (!max_memory /. 16.)
    end
  end
