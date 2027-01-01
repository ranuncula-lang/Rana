(* Values in the passing format (reference "Extensions") and the functions declared with `extern`. Writing and reading
   use their own stacks, so long lists do not use the host stack. *)
open Value

type xty = XNum | XFloat | XText | XBytes | XSum of xsum
and xsum = { mutable ctors : (ctor * xty list) array }

type spec = { m : Wasm_host.t; shown : string; what : string; fname : string; args : xty list; ret : xty; io : bool }

exception Mismatch

let u32 b n = Buffer.add_int32_le b (Int32.of_int n)
let str b s = u32 b (String.length s); Buffer.add_string b s

let encode vals =
  let b = Buffer.create 64 in
  let rec go = function
    | [] -> ()
    | (t, ty) :: rest -> (
      match (ty, Eval.force t) with
      | XNum, ((Int _ | Rat _) as x) ->
        let n = Num.num x in
        Buffer.add_char b (if Big.signum n < 0 then '\001' else '\000');
        str b (Big.to_bytes_le n);
        str b (Big.to_bytes_le (Num.den x));
        go rest
      | XFloat, Float f -> Buffer.add_int64_le b (Int64.bits_of_float f); go rest
      | (XText, Text s) | (XBytes, Bytes s) -> str b s; go rest
      | XSum s, Con (c, fs) ->
        u32 b c.tag;
        go (List.fold_right2 (fun t ty l -> (t, ty) :: l) (Array.to_list fs) (snd s.ctors.(c.tag)) rest)
      | _ -> Diag.internal "a value does not have the type of its extern")
  in
  go vals;
  Buffer.contents b

let decode ty s =
  let pos = ref 0 in
  let need k = if k < 0 || k > String.length s - !pos then raise Mismatch in
  let u32 () = need 4; let v = Wasm_host.u32 s !pos in pos := !pos + 4; if v < 0 then raise Mismatch; v in
  let str () = let n = u32 () in need n; let r = String.sub s !pos n in pos := !pos + n; r in
  (* frames: a constructor, the types of the fields left, the fields read (reversed) *)
  let rec read ty frames =
    match ty with
    | XNum ->
      need 1;
      let c = s.[!pos] in
      if c > '\001' then raise Mismatch;
      incr pos;
      let n = Big.of_bytes_le (str ()) in
      let d = Big.of_bytes_le (str ()) in
      if Big.signum d = 0 then raise Mismatch;
      give (Num.make (if c = '\001' then Big.neg n else n) d) frames
    | XFloat ->
      need 8;
      let f = Int64.float_of_bits (String.get_int64_le s !pos) in
      pos := !pos + 8;
      give (Float f) frames
    | XText -> let t = str () in if Cp.check_utf8 t <> Ok () then raise Mismatch; give (Text t) frames
    | XBytes -> give (Bytes (str ())) frames
    | XSum x -> (
      let k = u32 () in
      if k >= Array.length x.ctors then raise Mismatch;
      match x.ctors.(k) with
      | c, [] -> give (Con (c, Rt.no_args)) frames
      | c, t :: ts -> read t ((c, ts, []) :: frames))
  and give v = function
    | [] -> if !pos <> String.length s then raise Mismatch; v
    | (c, [], acc) :: up -> give (Con (c, Array.of_list (List.rev ({ v; m = 0 } :: acc)))) up
    | (c, t :: ts, acc) :: up -> read t ((c, ts, { v; m = 0 } :: acc) :: up)
  in
  read ty []

let call x args =
  let bytes = encode (List.combine (Array.to_list args) x.args) in
  if x.m.wasi.argv = [] then
    x.m.wasi <-
      { argv = x.shown :: !Rt.args;
        env = List.filter (fun kv -> Cp.check_utf8 kv = Ok ()) (Array.to_list (!Platform.environment ()));
        out = (fun s -> !Rt.out s); err = (fun s -> !Rt.err s) };
  match Wasm_host.call x.m x.fname bytes ~io:x.io with
  | out -> (
    try decode x.ret out
    with Mismatch | Invalid_argument _ ->
      Diag.runtime_code "R0007" ("the bytes returned by the wasm function " ^ x.what ^ " do not match the declared type"))
  | exception Wasm_host.Trap m -> Diag.runtime_code "R0008" ("the wasm function " ^ x.what ^ " trapped: " ^ m)
  | exception Wasm_host.Exited c -> raise (Rt.Exit_code (if c >= 0 && c <= 255 then c else 1))

(* each file once for a program: the module, or the code and message of the error *)
let modules : (string, Wasm_host.t) Hashtbl.t = Hashtbl.create 4
let base_dir = ref "."
let specs : (string, spec) Hashtbl.t = Hashtbl.create 4

let load shown path =
  match Hashtbl.find_opt modules path with
  | Some m -> Ok m
  | None -> (
    match if Platform.is_file path then Platform.read_bytes path else raise (Sys_error path) with
    | exception (Sys_error _ | Invalid_argument _) ->
      Error ("E0704", "cannot read the module file `" ^ shown ^ "`")
    | bytes -> (
      match Wasm_host.load bytes with
      | exception Wasm_host.Bad e -> Error ("E0705", "cannot load the module file `" ^ shown ^ "` as wasm: " ^ e)
      | m -> (
        match Wasm_host.abi m with
        | Some 2 -> Hashtbl.replace modules path m; Ok m
        | Some v ->
          Error
            ( "E0701",
              Printf.sprintf "the module `%s` uses ABI version %d (ranuncula_abi_version); Rana supports 2" shown v )
        | None ->
          Error
            ( "E0702",
              "the module `" ^ shown
              ^ "` does not export ranuncula_abi_version : () -> i32, which returns its ABI version" )
        | exception Wasm_host.Trap e ->
          Error ("E0703", "cannot call ranuncula_abi_version of the module `" ^ shown ^ "`: " ^ e))))

let find = Hashtbl.find specs

(* the function named key as a built-in *)
let value key x =
  let arity = List.length x.args in
  let prim op = Prim ({ name = x.what; parity = arity; strict_args = 0; op }, Rt.no_args) in
  if x.io then begin
    let act = { key = x.what; fails = false; stdio = false; run = Extern_call key } in
    if arity = 0 then Io_act (act, Rt.no_args) else prim (Act act)
  end
  else prim (Extern_call key)
