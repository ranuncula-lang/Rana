(* An HTTPS request with ocaml-tls, to see that it can be a part of one static program: main URL [CA.pem]. The
   certificate is verified with the roots of the system, or with those in CA.pem. HTTPS_PROXY is used if it is set. *)
open Net

let get what = function Ok x -> x | Error (`Msg m) -> fail "%s: %s" what m

(* ECDHE alone, as in rustls: with it the client uses the RSA of mirage-crypto for signatures only *)
let ciphers : Tls.Ciphersuite.ciphersuite list =
  [ `AES_128_GCM_SHA256; `AES_256_GCM_SHA384; `CHACHA20_POLY1305_SHA256; `ECDHE_RSA_WITH_AES_128_GCM_SHA256;
    `ECDHE_RSA_WITH_AES_256_GCM_SHA384; `ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256;
    `ECDHE_ECDSA_WITH_AES_128_GCM_SHA256; `ECDHE_ECDSA_WITH_AES_256_GCM_SHA384;
    `ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256 ]

let groups : Tls.Core.group list = [ `X25519; `P256; `P384; `P521 ]

let () =
  Mirage_crypto_rng_unix.use_default ();
  let fd, host, path = open_url Sys.argv.(1) in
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
    get "the configuration" (Tls.Config.client ~authenticator ~ciphers ~groups ?peer_name ?ip ())
  in
  match Tls_unix.client_of_fd config ?host:peer_name fd with
  | exception Tls_unix.Tls_alert a -> fail "refused by the server: %s" (Tls.Packet.alert_type_to_string a)
  | exception Tls_unix.Tls_failure f -> fail "refused: %s" (Fmt.to_to_string Tls.Engine.pp_failure f)
  | t ->
    Option.iter
      (fun (e : Tls.Core.epoch_data) -> print_endline (Fmt.to_to_string Tls.Core.pp_tls_version e.protocol_version))
      (Tls_unix.epoch t);
    Net.get host path ~write:(Tls_unix.write t) ~read:(fun b -> try Tls_unix.read t b with Tls_unix.Closed_by_peer -> 0)
