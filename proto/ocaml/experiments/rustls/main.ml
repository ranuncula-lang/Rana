(* The HTTPS request of experiments/tls with rustls instead of ocaml-tls: main URL [CA.pem]. *)
type tls

external connect : Unix.file_descr -> string -> string -> tls = "rana_tls_connect"
external version : tls -> int = "rana_tls_version"
external write : tls -> string -> unit = "rana_tls_write"
external read : tls -> bytes -> int = "rana_tls_read"

let () =
  let fd, host, path = Net.open_url Sys.argv.(1) in
  match connect fd host (if Array.length Sys.argv > 2 then Sys.argv.(2) else "") with
  | exception Failure m -> Net.fail "refused: %s" m
  | t ->
    Printf.printf "TLS 1.%d\n" (version t - 0x301);
    Net.get host path ~write:(write t) ~read:(read t)
