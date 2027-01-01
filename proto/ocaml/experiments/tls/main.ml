(* An HTTPS request with ocaml-tls, to see that it can be a part of one static program: main URL [CA.pem]. The
   certificate is verified with the roots of the system, or with those in CA.pem. HTTPS_PROXY is used if it is set. *)
let fail fmt = Printf.ksprintf (fun s -> prerr_endline s; exit 1) fmt
let get what = function Ok x -> x | Error (`Msg m) -> fail "%s: %s" what m

(* http://HOST[:PORT]/PATH *)
let split_url url =
  Scanf.sscanf url "%_[a-z]://%[^/]%s" (fun at path ->
      let host, port =
        match String.split_on_char ':' at with [ h; p ] -> (h, int_of_string p) | _ -> (at, 443)
      in
      (host, port, if path = "" then "/" else path))

let connect host port =
  match Unix.getaddrinfo host (string_of_int port) [ AI_SOCKTYPE SOCK_STREAM ] with
  | [] -> fail "%s: the name cannot be resolved" host
  | a :: _ ->
    let fd = Unix.socket ~cloexec:true a.ai_family a.ai_socktype 0 in
    Unix.connect fd a.ai_addr;
    fd

let through_proxy proxy host port =
  let ph, pp, _ = split_url proxy in
  let fd = connect ph pp in
  let req = Printf.sprintf "CONNECT %s:%d HTTP/1.1\r\nHost: %s:%d\r\n\r\n" host port host port in
  ignore (Unix.write_substring fd req 0 (String.length req));
  let b = Buffer.create 200 and c = Bytes.create 1 in
  while not (String.ends_with ~suffix:"\r\n\r\n" (Buffer.contents b)) do
    if Unix.read fd c 0 1 = 0 then fail "the proxy closed the connection";
    Buffer.add_bytes b c
  done;
  if not (String.starts_with ~prefix:"HTTP/1.1 200" (Buffer.contents b)) then fail "the proxy refused: %s" (Buffer.contents b);
  fd

let () =
  Mirage_crypto_rng_unix.use_default ();
  let host, port, path = split_url Sys.argv.(1) in
  let authenticator =
    if Array.length Sys.argv > 2 then
      let pem = In_channel.with_open_bin Sys.argv.(2) In_channel.input_all in
      X509.Authenticator.chain_of_trust ~time:(fun () -> Some (Ptime_clock.now ()))
        (get "the certificates" (X509.Certificate.decode_pem_multiple pem))
    else get "the roots of the system" (Ca_certs.authenticator ())
  in
  let peer_name = Result.to_option (Result.bind (Domain_name.of_string host) Domain_name.host) in
  let ip = Result.to_option (Ipaddr.of_string host) in
  let config =
    get "the configuration" (match ip with Some ip -> Tls.Config.client ~authenticator ~ip () | None -> Tls.Config.client ~authenticator ?peer_name ())
  in
  let fd = match Sys.getenv_opt "HTTPS_PROXY" with Some p -> through_proxy p host port | None -> connect host port in
  match Tls_unix.client_of_fd config ?host:peer_name fd with
  | exception Tls_unix.Tls_alert a -> fail "refused by the server: %s" (Tls.Packet.alert_type_to_string a)
  | exception Tls_unix.Tls_failure f -> fail "refused: %s" (Fmt.to_to_string Tls.Engine.pp_failure f)
  | t ->
    Option.iter
      (fun (e : Tls.Core.epoch_data) -> print_endline (Fmt.to_to_string Tls.Core.pp_tls_version e.protocol_version))
      (Tls_unix.epoch t);
    Tls_unix.write t (Printf.sprintf "GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: rana\r\nConnection: close\r\n\r\n" path host);
    let all = Buffer.create 10000 and b = Bytes.create 10000 in
    let rec go () = match Tls_unix.read t b with 0 -> () | n -> Buffer.add_subbytes all b 0 n; go () in
    (try go () with Tls_unix.Closed_by_peer -> ());
    let s = Buffer.contents all in
    Printf.printf "%s (%d bytes)\n" (String.trim (List.hd (String.split_on_char '\n' s))) (String.length s)
