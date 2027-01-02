(* The native program: `extern` with wasmi, an interpreter in Rust, through the standard C API, and https with rustls
   (rust/). *)
open Rana

type inst
external create : string -> (string -> int array -> int) -> inst = "rana_c_new"
external valid : string -> bool = "rana_c_valid"
external call : inst -> string -> int array -> int = "rana_c_call"
external close : inst -> unit = "rana_c_close"
external read : inst -> int -> int -> string = "rana_c_read"
external write : inst -> int -> string -> unit = "rana_c_write"

module Files = Rana_host.Wasi.Make (Wasi_system)

let engine bytes =
  if not (valid bytes) then raise (Wasm_host.Bad "not a valid module");
  fun (wasi : Wasm_host.wasi option) ->
    let self = ref None and files = lazy (Files.create (Option.get wasi)) in
    let read p n = read (Option.get !self) p n and write p s = write (Option.get !self) p s in
    let import name args =
      match wasi with
      | Some w -> Files.call (Lazy.force files) w name args ~wide:(fun i -> Int64.of_int args.(i)) ~read ~write
      | None -> raise (Wasm_host.Trap ("the import " ^ name ^ " is not provided"))
    in
    let i = try create bytes import with Failure e -> raise (Wasm_host.trap e) in
    self := Some i;
    { Wasm_host.read; write; close = (fun () -> close i); call = (fun f a -> try call i f (Array.of_list a) with Failure e -> raise (Wasm_host.trap e)) }

type tls
external tls_new : string -> tls = "rana_tls_new"
external tls_handshaking : tls -> bool = "rana_tls_handshaking"
external tls_output : tls -> string = "rana_tls_output"
external tls_input : tls -> bytes -> int -> unit = "rana_tls_input"
external tls_write : tls -> string -> int -> int = "rana_tls_write"
external tls_read : tls -> bytes -> int = "rana_tls_read"
external addresses : string -> float -> Unix.inet_addr list option = "rana_addresses" (* the last one first *)

let tls host =
  let t = tls_new host in
  { Rana_host.Http_client.handshaking = (fun () -> tls_handshaking t); output = (fun () -> tls_output t);
    input = tls_input t; write = tls_write t; read = tls_read t }

let () =
  Rana_host.Http_client.tls := Some tls;
  Rana_host.Http_client.addresses :=
    (fun host deadline -> match addresses host deadline with Some l -> List.rev l | None -> raise Rana_host.Http_client.Timeout);
  Wasm_host.engine := Some engine;
  Rana_host.Native.main ()
