(* `extern` with wasmtime, linked statically through its C API. *)
open Rana

type modul
type inst
external modul : string -> modul = "rana_wt_module"
external create : modul -> (string -> int array -> int) -> inst = "rana_wt_new"
external call : inst -> string -> int array -> int = "rana_wt_call"
external close : inst -> unit = "rana_wt_close"
external read : inst -> int -> int -> string = "rana_wt_read"
external write : inst -> int -> string -> unit = "rana_wt_write"

let engine bytes =
  let m = try modul bytes with Failure e -> raise (Wasm_host.Bad e) in
  let run f = try f () with Failure e -> raise (Wasm_host.Trap e) in
  fun (wasi : Wasm_host.wasi option) ->
    let self = ref None in
    let read p n = read (Option.get !self) p n and write p s = write (Option.get !self) p s in
    let import name args =
      match wasi with
      | Some w -> Wasm_host.wasi_call w name args ~read ~write
      | None -> raise (Wasm_host.Trap ("the import " ^ name ^ " is not provided"))
    in
    let i = run (fun () -> create m import) in
    self := Some i;
    { Wasm_host.read; write; close = (fun () -> close i); call = (fun f a -> run (fun () -> call i f (Array.of_list a))) }

let () =
  Wasm_host.engine := Some engine;
  Rana_host.Native.main ()
