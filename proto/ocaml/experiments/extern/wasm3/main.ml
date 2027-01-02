(* `extern` with wasm3, an interpreter in C that is compiled into the program. *)
open Rana

type inst
external create : string -> (string -> int array -> int) -> inst = "rana_m3_new"
external call : inst -> string -> int array -> int = "rana_m3_call"
external close : inst -> unit = "rana_m3_close"
external read : inst -> int -> int -> string = "rana_m3_read"
external write : inst -> int -> string -> unit = "rana_m3_write"

let engine bytes =
  fun (wasi : Wasm_host.wasi option) ->
    let self = ref None in
    let read p n = read (Option.get !self) p n and write p s = write (Option.get !self) p s in
    let import name args =
      match wasi with
      | Some w -> Wasm_host.wasi_call w name args ~read ~write
      | None -> raise (Wasm_host.Trap ("the import " ^ name ^ " is not provided"))
    in
    let i = try create bytes import with Failure e -> raise (Wasm_host.Bad e) in
    self := Some i;
    { Wasm_host.read; write; close = (fun () -> close i); call = (fun f a -> try call i f (Array.of_list a) with Failure e -> raise (Wasm_host.trap e)) }

let () =
  Wasm_host.engine := Some engine;
  Rana_host.Native.main ()
