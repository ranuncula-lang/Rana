(* What the two HTTPS clients, experiments/tls and experiments/rustls, share. *)
let fail fmt = Printf.ksprintf (fun s -> prerr_endline s; exit 1) fmt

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

(* a connection to the host of an https URL, by HTTPS_PROXY if it is set, and its host and path *)
let open_url url =
  let host, port, path = split_url url in
  ((match Sys.getenv_opt "HTTPS_PROXY" with Some p -> through_proxy p host port | None -> connect host port), host, path)

(* a GET over a TLS connection; the status line and the length of the answer are printed *)
let get host path ~write ~read =
  write (Printf.sprintf "GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: rana\r\nConnection: close\r\n\r\n" path host);
  let all = Buffer.create 10000 and b = Bytes.create 10000 in
  let rec go () = match read b with 0 -> () | n -> Buffer.add_subbytes all b 0 n; go () in
  go ();
  let s = Buffer.contents all in
  Printf.printf "%s (%d bytes)\n" (String.trim (List.hd (String.split_on_char '\n' s))) (String.length s)
