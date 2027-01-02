(* Wasm extensions (reference "Extensions"), without the engine: what a module imports and exports, the calls in the
   passing format version 2, and the part of WASI 0.1 that small modules use. The program sets `engine`. *)

exception Trap of string
exception Exited of int (* proc_exit *)

(* What is said of a trap, for the texts of all engines: wasmi, V8, SpiderMonkey, JavaScriptCore, wasmtime and the
   reference interpreter. They draw the lines between the kinds in different places, so a kind here takes in what any
   of them takes together. test/traps has one of each *)
let traps =
  [ ("unreachable code was executed", [ "unreachable" ]);
    ("division by zero", [ "by zero"; "byzero" ]);
    ( "an indirect call found no function or one of another type",
      [ "call_indirect to"; "indirect call"; "indirectcall"; "signature"; "null function"; "uninitialized element" ] );
    ( "a result does not fit in an integer",
      [ "integer overflow"; "integeroverflow"; "unrepresentable"; "to integer"; "tointeger"; "trunc operation" ] );
    ("its calls are nested too deeply", [ "stack"; "too much recursion" ]);
    ("an access outside the memory or a table", [ "out of bounds"; "outofbounds"; "undefined element" ]) ]

(* the exception for a trap with this text of an engine *)
let trap text =
  let text = String.lowercase_ascii text in
  let says part = Text_fns.find part text 0 >= 0 in
  match List.find_opt (fun (_, parts) -> List.exists says parts) traps with
  | Some (kind, _) -> Trap kind
  | None -> Trap "the engine stopped it"

exception Bad of string (* not a module the engine can load *)

type wasi = { argv : string list; env : string list; out : string -> unit; err : string -> unit }

(* an instance; positions and results are i32 as an int *)
type inst = { call : string -> int list -> int; read : int -> int -> string; write : int -> string -> unit; close : unit -> unit }

(* the bytes of a module to a function that makes instances. Without wasi, every import traps *)
type engine = string -> wasi option -> inst

let engine : engine option ref = ref None

(* ---- the sections: imports, exported functions and their types ---- *)
type info = {
  imports : (string * string) list;
  functions_only : bool; (* all imports are functions *)
  exports : (string * bool) list (* whether its type is () -> i32 *)
}

let scan b =
  let pos = ref 8 in
  let byte () = let c = Char.code b.[!pos] in incr pos; c in
  let rec u sh = let c = byte () in let v = (c land 127) lsl sh in if c > 127 then v lor u (sh + 7) else v in
  let u () = u 0 in
  let name () = let n = u () in let s = String.sub b !pos n in pos := !pos + n; s in
  let limits () = let f = byte () in ignore (u ()); if f land 1 = 1 then ignore (u ()) in
  let many f = let n = u () in List.init n (fun _ -> f ()) in
  let types = ref [||] and funcs = ref [] and imports = ref [] and exports = ref [] and functions_only = ref true in
  let rec go () =
    if !pos < String.length b then begin
      let id = byte () in
      let len = u () in
      let stop = !pos + len in
      (match id with
      | 1 ->
        types :=
          Array.of_list
            (many (fun () ->
                 if byte () <> 0x60 then raise (Bad "a type that is not a function type");
                 let ps = many byte in
                 let rs = many byte in
                 ps = [] && rs = [ 0x7f ]))
      | 2 ->
        imports :=
          many (fun () ->
              let m = name () in
              let n = name () in
              let kind = byte () in
              if kind <> 0 then functions_only := false;
              (match kind with
              | 0 -> funcs := u () :: !funcs
              | 1 -> ignore (byte ()); limits ()
              | 2 -> limits ()
              | _ -> ignore (byte ()); ignore (byte ()));
              (m, n))
      | 3 -> funcs := List.rev_append (many u) !funcs
      | 7 ->
        let fs = Array.of_list (List.rev !funcs) in
        exports :=
          List.concat (many (fun () -> let n = name () in let k = byte () in let i = u () in if k = 0 then [ (n, !types.(fs.(i))) ] else []))
      | _ -> ());
      pos := stop;
      go ()
    end
  in
  if String.length b < 8 || String.sub b 0 8 <> "\000asm\001\000\000\000" then raise (Bad "not a wasm module");
  (try go () with Invalid_argument _ -> raise (Bad "unexpected end of the module"));
  { imports = !imports; functions_only = !functions_only; exports = !exports }

(* ---- modules ---- *)
type t = { info : info; make : wasi option -> inst; mutable kept : inst option; mutable wasi : wasi }

let make info make = { info; make; kept = None; wasi = { argv = []; env = []; out = ignore; err = ignore } }

let load bytes =
  match !engine with
  | None -> raise (Bad "this version of Rana has no wasm engine")
  | Some e ->
    let info = scan bytes in
    let instances = e bytes in
    if not info.functions_only then raise (Bad "only functions can be imported");
    make info instances

let has m f = List.mem_assoc f m.info.exports

let fresh m =
  let i = m.make (Some m.wasi) in
  if has m "_initialize" then ignore (i.call "_initialize" []);
  i

let kept m = match m.kept with Some i -> i | None -> let i = fresh m in m.kept <- Some i; i
let abi m =
  if List.assoc_opt "ranuncula_abi_version" m.info.exports <> Some true then None
  else Some ((m.make None).call "ranuncula_abi_version" [])

let u32 s i = Int32.to_int (String.get_int32_le s i) land (if Sys.int_size > 32 then 0xffffffff else -1)

(* argument bytes to memory from `alloc`; the function returns the position of (position, length) of the result *)
let call_in m i f args =
  let out_of what g = try g () with Invalid_argument _ -> raise (Trap (what ^ " outside the memory")) in
  let n = String.length args in
  let p = i.call "alloc" [ n ] in
  out_of "the argument location is" (fun () -> i.write p args);
  let r = i.call f [ p; n ] in
  let h = out_of "the result location is" (fun () -> i.read r 8) in
  let pos = u32 h 0 and len = u32 h 4 in
  let out = out_of "the result bytes are" (fun () -> i.read pos len) in
  if has m "dealloc" then begin ignore (i.call "dealloc" [ p; n ]); ignore (i.call "dealloc" [ pos; len ]) end;
  out

(* functions declared with Io, and those of modules with imports, share one instance; others get a fresh one *)
let call m f args ~io =
  if io || m.info.imports <> [] then call_in m (kept m) f args
  else begin
    let i = fresh m in
    Fun.protect ~finally:i.close (fun () -> call_in m i f args)
  end

(* ---- WASI for engines that have none: args, environ, writing to 1 and 2, reading 0, random_get, proc_exit ---- *)
(* f, a function of WASI that got addresses of the module: one outside its memory is a trap *)
let in_memory f = try f () with Invalid_argument _ -> raise (trap "out of bounds")

let wasi_call (w : wasi) name (a : int array) ~(read : int -> int -> string) ~(write : int -> string -> unit) =
  let w32 p v = let b = Bytes.create 4 in Bytes.set_int32_le b 0 (Int32.of_int v); write p (Bytes.to_string b) in
  let strings l = List.map (fun s -> s ^ "\000") l in
  let sizes l = w32 a.(0) (List.length l); w32 a.(1) (List.fold_left (fun n s -> n + String.length s) 0 (strings l)); 0 in
  let get l =
    ignore (List.fold_left (fun (i, p) s -> w32 (a.(0) + (4 * i)) p; write p s; (i + 1, p + String.length s)) (0, a.(1)) (strings l));
    0
  in
  let iov i = let s = read (a.(1) + (8 * i)) 8 in (u32 s 0, u32 s 4) in
  in_memory @@ fun () ->
  match name with
  | "args_sizes_get" -> sizes w.argv
  | "args_get" -> get w.argv
  | "environ_sizes_get" -> sizes w.env
  | "environ_get" -> get w.env
  | "fd_write" when a.(0) = 1 || a.(0) = 2 ->
    let s = String.concat "" (List.init a.(2) (fun i -> let p, n = iov i in read p n)) in
    (if a.(0) = 1 then w.out else w.err) s;
    w32 a.(3) (String.length s);
    0
  | "fd_read" when a.(0) = 0 && a.(2) > 0 ->
    let p, n = iov 0 in
    let b = Bytes.create n in
    let k = input stdin b 0 n in
    write p (Bytes.sub_string b 0 k);
    w32 a.(3) k;
    0
  | "random_get" -> write a.(0) (!Platform.random_bytes a.(1)); 0
  | "proc_exit" -> raise (Exited a.(0))
  | "fd_close" | "fd_fdstat_get" | "fd_seek" | "fd_prestat_get" | "fd_prestat_dir_name" -> 8 (* EBADF *)
  | _ -> 52 (* ENOSYS *)
