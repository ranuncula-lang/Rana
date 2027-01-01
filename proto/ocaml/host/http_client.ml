(* Http.send of the native program: HTTP/1.1, one connection for each request. What is observable is as in the Scala
   version (the client of the JDK): the redirects, the time limit over all of them, and the reasons of a NetworkError.
   The TLS library is a hook: the program sets `tls`. *)
open Rana

exception Failed of string (* a reason; the URL is put before it *)
exception Timeout

let failed fmt = Printf.ksprintf (fun s -> raise (Failed s)) fmt

(* a TLS client without input and output of its own. Its functions raise Failure with the reason *)
type tls = {
  handshaking : unit -> bool;
  output : unit -> string;              (* what is to be sent now; "" for nothing *)
  input : bytes -> int -> unit;         (* received from the network; 0 bytes at its end *)
  write : string -> int -> int;         (* the text from this position on; the number of bytes taken *)
  read : bytes -> int;                  (* 0 at the end, -1 if more input is needed *)
}

let tls : (string -> tls) option ref = ref None (* for the host of this name *)

(* ---- URLs (RFC 3986) ---- *)
type reference = { scheme : string option; authority : string option; path : string; query : string option }

let from = Url_fns.from

let split s =
  let s, _ = match String.index_opt s '#' with Some i -> (String.sub s 0 i, ()) | None -> (s, ()) in
  let s, query = match String.index_opt s '?' with Some i -> (String.sub s 0 i, Some (from s (i + 1))) | None -> (s, None) in
  let scheme, s =
    match String.index_opt s ':' with
    | Some i when i > 0 && Url_fns.is_alpha s.[0] && Url_fns.forall Url_fns.is_scheme (String.sub s 0 i) ->
      (Some (String.lowercase_ascii (String.sub s 0 i)), from s (i + 1))
    | _ -> (None, s)
  in
  if String.starts_with ~prefix:"//" s then
    let stop = Option.value ~default:(String.length s) (String.index_from_opt s 2 '/') in
    { scheme; authority = Some (String.sub s 2 (stop - 2)); path = from s stop; query }
  else { scheme; authority = None; path = s; query }

(* without the segments `.` and `..` *)
let remove_dots path =
  let rec go out = function
    | [] -> List.rev out
    | [ "." ] -> List.rev ("" :: out)
    | [ ".." ] -> List.rev ("" :: up out)
    | "." :: l -> go out l
    | ".." :: l -> go (up out) l
    | x :: l -> go (x :: out) l
  and up = function [ "" ] | [] -> [ "" ] | _ :: l -> l in
  String.concat "/" (go [] (String.split_on_char '/' path))

let resolve base r =
  if r.scheme <> None then r
  else if r.authority <> None then { r with scheme = base.scheme }
  else
    let path, query =
      if r.path = "" then (base.path, if r.query = None then base.query else r.query)
      else if r.path.[0] = '/' then (remove_dots r.path, r.query)
      else
        let folder = match String.rindex_opt base.path '/' with Some i -> String.sub base.path 0 (i + 1) | None -> "/" in
        (remove_dots (folder ^ r.path), r.query)
    in
    { base with path; query }

(* a character that no URL has, as the JDK reports it; those outside ASCII are sent as %XX *)
let check_url s =
  let where = ref "path" and index = ref 0 in
  String.iteri
    (fun i c ->
      if c = '?' then where := "query" else if c = '#' then where := "fragment";
      if c <= ' ' || c = '\x7f' || String.contains "\"<>\\^`{|}" c then
        failed "Illegal character in %s at index %d: %s" !where !index s;
      if c = '%' && not (Url_fns.encoded s i) then failed "Malformed escape pair at index %d: %s" !index s;
      if Char.code c land 0xc0 <> 0x80 then incr index)
    s

type target = { https : bool; host : string; port : int; authority : string; path : string }

let target shown r =
  let https = match r.scheme with Some "https" -> true | Some "http" -> false | s -> failed "invalid URI scheme %s" (Option.value ~default:"" s) in
  let unsupported () = failed "unsupported URI %s" shown in
  let authority =
    match r.authority with
    | None -> unsupported ()
    | Some a -> ( match String.rindex_opt a '@' with Some i -> from a (i + 1) | None -> a)
  in
  let host, port =
    match String.rindex_opt authority ':' with
    | Some i when not (String.contains_from authority i ']') -> (String.sub authority 0 i, from authority (i + 1))
    | _ -> (authority, "")
  in
  let n = String.length host in
  let bracketed = n > 2 && host.[0] = '[' && host.[n - 1] = ']' in
  let name = if bracketed then String.sub host 1 (n - 2) else host in
  let ok c = Url_fns.is_alpha c || Url_fns.is_digit c || c = '-' || c = '.' || c = '_' in
  if not (if bracketed then Url_fns.ipv6 name else name <> "" && Url_fns.forall ok name) then unsupported ();
  if not (Url_fns.forall Url_fns.is_digit port) then unsupported ();
  let number =
    if port = "" then if https then 443 else 80
    else match int_of_string_opt ("0u" ^ port) with Some p when p <= 65535 -> p | _ -> failed "port out of range:%s" port
  in
  let path = (if r.path = "" then "/" else r.path) ^ match r.query with Some q -> "?" ^ q | None -> "" in
  { https; host = String.lowercase_ascii name; port = number; path = Url_fns.encode_with (fun _ -> true) path;
    authority = (if port = "" then host else host ^ ":" ^ port) }

(* ---- the connection ---- *)
let left deadline =
  let s = deadline -. Unix.gettimeofday () in
  if s <= 0. then raise Timeout else s

(* the addresses of a host. Without the hook the system's search, which may take longer than the deadline *)
let addresses : (string -> float -> Unix.inet_addr list) ref =
  ref (fun host _ ->
      List.filter_map
        (fun (a : Unix.addr_info) -> match a.ai_addr with ADDR_INET (i, _) -> Some i | _ -> None)
        (Unix.getaddrinfo host "" [ AI_SOCKTYPE SOCK_STREAM ]))

let rec wait ~write fd deadline =
  let s = left deadline in
  match if write then Unix.select [] [ fd ] [] s else Unix.select [ fd ] [] [] s with
  | [], [], _ -> wait ~write fd deadline
  | _ -> ()
  | exception Unix.Unix_error (EINTR, _, _) -> wait ~write fd deadline

(* the addresses are tried in turn *)
let rec connect deadline port = function
  | [] -> failed "the host name cannot be resolved"
  | a :: rest -> (
    let fd = Unix.socket ~cloexec:true (Unix.domain_of_sockaddr (ADDR_INET (a, port))) SOCK_STREAM 0 in
    match
      Unix.set_nonblock fd;
      (try Unix.connect fd (ADDR_INET (a, port)) with Unix.Unix_error ((EINPROGRESS | EINTR), _, _) -> ());
      (* with more addresses to try, one that does not answer takes only its part of the time *)
      let until = if rest = [] then deadline else Unix.gettimeofday () +. (left deadline /. float_of_int (1 + List.length rest)) in
      wait ~write:true fd until;
      Option.iter (fun e -> raise (Unix.Unix_error (e, "connect", ""))) (Unix.getsockopt_error fd)
    with
    | () -> Unix.setsockopt fd TCP_NODELAY true; fd
    | exception e -> (
      Unix.close fd;
      match e with
      | (Timeout | Unix.Unix_error _) when rest <> [] -> connect deadline port rest
      | Unix.Unix_error (ECONNREFUSED, _, _) -> failed "cannot connect"
      | Unix.Unix_error (e, _, _) -> failed "cannot connect: %s" (Unix.error_message e)
      | e -> raise e))

let rec receive fd deadline b =
  match Unix.read fd b 0 (Bytes.length b) with
  | n -> n
  | exception Unix.Unix_error ((EAGAIN | EWOULDBLOCK), _, _) -> wait ~write:false fd deadline; receive fd deadline b
  | exception Unix.Unix_error (EINTR, _, _) -> receive fd deadline b
  | exception Unix.Unix_error (e, _, _) -> failed "%s" (Unix.error_message e)

(* A server may answer and close before it has read everything. So a failure to send is not reported here: the answer is
   read, or its absence reported. A server that sends a long answer while it still reads a long body, and waits for both,
   ends with the timeout: nothing is read while there is something to send *)
let send fd deadline s =
  let rec go i =
    if i < String.length s then
      match Unix.write_substring fd s i (String.length s - i) with
      | n -> go (i + n)
      | exception Unix.Unix_error ((EAGAIN | EWOULDBLOCK), _, _) -> wait ~write:true fd deadline; go i
      | exception Unix.Unix_error (EINTR, _, _) -> go i
      | exception Unix.Unix_error ((EPIPE | ECONNRESET), _, _) -> ()
      | exception Unix.Unix_error (e, _, _) -> failed "%s" (Unix.error_message e)
  in
  go 0

(* the functions that send and receive over a connection: itself, or TLS on it *)
let secured fd deadline host =
  match !tls with
  | None -> failed "TLS: this version of rana has no https"
  | Some start ->
    let guard f = try f () with Failure m -> failed "TLS: %s" m in
    let t = guard (fun () -> start host) in
    let flush () = match t.output () with "" -> () | s -> send fd deadline s in
    let b = Bytes.create 16384 in
    let more () =
      let n = receive fd deadline b in
      (* on a failure there is an alert to send, which says why *)
      match t.input b n with
      | () -> flush (); n
      | exception e -> (try flush () with Failed _ | Timeout -> ()); raise e
    in
    guard (fun () ->
        flush ();
        while t.handshaking () do if more () = 0 && t.handshaking () then failwith "the connection was closed in the handshake" done);
    let rec write s i = if i < String.length s then begin let n = t.write s i in flush (); write s (i + n) end in
    let rec read b = match t.read b with -1 -> ignore (more ()); read b | n -> n in
    ((fun s -> guard (fun () -> write s 0)), fun b -> guard (fun () -> read b))

(* ---- one request and its response ---- *)
let max_head = 1 lsl 20

let latin1 s =
  if Url_fns.ascii s then s
  else begin let b = Buffer.create (String.length s * 2) in String.iter (fun c -> Cp.add b (Char.code c)) s; Buffer.contents b end

(* reading with what was received but not yet used *)
type reader = { more : bytes -> int; buf : bytes; mutable pos : int; mutable stop : int }

let closed () = failed "the connection was closed before the end of the response"
let fill r = r.pos <- 0; r.stop <- r.more r.buf; r.stop > 0

let line r budget =
  let b = Buffer.create 80 in
  let rec go () =
    if r.pos = r.stop && not (fill r) then closed ();
    let c = Bytes.get r.buf r.pos in
    r.pos <- r.pos + 1;
    decr budget;
    if !budget < 0 then failed "the headers of the response are too long";
    if c <> '\n' then begin Buffer.add_char b c; go () end
  in
  go ();
  let s = Buffer.contents b in
  if String.ends_with ~suffix:"\r" s then String.sub s 0 (String.length s - 1) else s

(* n bytes, or those up to the end *)
let rec take r out n =
  if n <> 0 then
    if r.pos = r.stop && not (fill r) then (if n > 0 then closed ())
    else begin
      let have = r.stop - r.pos in
      let k = if n < 0 then have else min n have in
      Buffer.add_subbytes out r.buf r.pos k;
      r.pos <- r.pos + k;
      Rt.check_len (Buffer.length out);
      take r out (if n < 0 then n else n - k)
    end

let bad () = failed "the response is not valid HTTP"

let rec fields r budget acc =
  match line r budget with
  | "" -> List.rev acc
  | s -> (
    match (String.index_opt s ':', acc) with
    (* a line that continues the one before *)
    | _, (k, v) :: rest when s.[0] = ' ' || s.[0] = '\t' -> fields r budget ((k, v ^ " " ^ String.trim s) :: rest)
    | Some i, _ when i > 0 && s.[0] <> ' ' ->
      fields r budget ((String.lowercase_ascii (latin1 (String.sub s 0 i)), latin1 (String.trim (from s (i + 1)))) :: acc)
    | _ -> bad ())

let size ~hex s =
  let s = String.trim s in
  let digits = String.length s in
  if digits = 0 || digits > 15 || not (Url_fns.forall (if hex then Url_fns.is_hex else Url_fns.is_digit) s) then bad ();
  int_of_string ((if hex then "0x" else "0u") ^ s)

let rec chunks r out =
  let l = line r (ref 65536) in
  match size ~hex:true (List.hd (String.split_on_char ';' l)) with
  | 0 -> ignore (fields r (ref max_head) []) (* the trailer *)
  | n -> take r out n; if line r (ref 2) <> "" then bad (); chunks r out

(* the status and the headers *)
let head r =
  let budget = ref max_head in
  let status =
    match String.split_on_char ' ' (line r budget) with
    | v :: s :: _ when String.starts_with ~prefix:"HTTP/1." v && String.length s = 3 -> size ~hex:false s
    | _ -> bad ()
  in
  (status, fields r budget [])

let rec response meth r =
  let status, hs = head r in
  let all k = List.filter_map (fun (n, v) -> if n = k then Some v else None) hs in
  if status < 200 && status <> 101 then response meth r
  else begin
    let out = Buffer.create 1024 in
    (if meth <> "HEAD" && status <> 204 && status <> 304 && status <> 101 then
       match (all "transfer-encoding", List.concat_map (String.split_on_char ',') (all "content-length")) with
       | [], [] -> take r out (-1)
       | [], n :: others ->
         let n = size ~hex:false n in
         if List.exists (fun m -> size ~hex:false m <> n) others then bad ();
         take r out n
       | [ c ], _ when String.lowercase_ascii c = "chunked" -> chunks r out
       | l, _ -> failed "the transfer coding %s is not supported" (String.concat ", " l));
    (status, hs, Buffer.contents out)
  end

(* these are the client's own; given ones are left out *)
let restricted = [ "connection"; "content-length"; "expect"; "host"; "upgrade"; "transfer-encoding"; "proxy-authorization" ]

let request_text meth t headers body =
  let b = Buffer.create 500 in
  let add k v = Buffer.add_string b k; Buffer.add_string b ": "; Buffer.add_string b v; Buffer.add_string b "\r\n" in
  Buffer.add_string b (Printf.sprintf "%s %s HTTP/1.1\r\n" meth t.path);
  add "Host" t.authority;
  add "Connection" "close";
  let given n = List.exists (fun (k, _) -> String.lowercase_ascii k = n) headers in
  if not (given "user-agent") then add "User-Agent" "rana";
  if body <> "" || List.mem meth [ "POST"; "PUT"; "PATCH" ] then add "Content-Length" (string_of_int (String.length body));
  List.iter (fun (k, v) -> if not (List.mem (String.lowercase_ascii k) restricted) then add k v) headers;
  Buffer.add_string b "\r\n";
  Buffer.contents b

let reader more = { more; buf = Bytes.create 65536; pos = 0; stop = 0 }

(* ---- proxies: HTTP_PROXY, HTTPS_PROXY and NO_PROXY, the names in small letters first ---- *)
let environment name =
  match Platform.getenv (String.lowercase_ascii name) with
  | Some v -> Some v
  (* in a CGI program HTTP_PROXY is the header `Proxy` of the request *)
  | None when name = "HTTP_PROXY" && Platform.getenv "REQUEST_METHOD" <> None -> None
  | None -> Platform.getenv name

external bytes_of_address : Unix.inet_addr -> string = "%identity" (* 4 or 16 bytes, as the library makes them *)

let bits s =
  match Unix.inet_addr_of_string s with
  | a ->
    let b = bytes_of_address a in
    Some (String.length b, b)
  | exception Failure _ -> None

(* an entry of NO_PROXY: `*`, a domain with its subdomains, an address, or a network such as 10.0.0.0/8; a port may follow *)
let excludes host port entry =
  let entry = String.lowercase_ascii entry in
  let name, of_port =
    match (String.index_opt entry ':', String.rindex_opt entry ':', String.rindex_opt entry ']') with
    | Some i, Some j, None when i = j -> (String.sub entry 0 i, from entry (i + 1))
    | _, Some j, Some b when j = b + 1 -> (String.sub entry 0 j, from entry (j + 1))
    | _ -> (entry, "")
  in
  let n = String.length name in
  let name = if n > 2 && name.[0] = '[' && name.[n - 1] = ']' then String.sub name 1 (n - 2) else name in
  (of_port = "" || of_port = string_of_int port)
  &&
  match String.index_opt name '/' with
  | Some i -> (
    match (bits host, bits (String.sub name 0 i), int_of_string_opt (from name (i + 1))) with
    | Some (n, a), Some (m, b), Some k when n = m && k >= 0 && k <= n * 8 ->
      let bit s i = Char.code s.[i / 8] lsr (7 - (i mod 8)) land 1 in
      let rec same i = i = k || (bit a i = bit b i && same (i + 1)) in
      same 0
    | _ -> false)
  | None ->
    let cut p s = if String.starts_with ~prefix:p s then from s (String.length p) else s in
    let domain = cut "." (cut "*" name) in
    name = "*" || (domain <> "" && (host = domain || String.ends_with ~suffix:("." ^ domain) host))
    || match (bits host, bits name) with Some a, Some b -> a = b | _ -> false

type proxy = { address : target; credentials : string option }

let proxy_for t =
  match environment (if t.https then "HTTPS_PROXY" else "HTTP_PROXY") with
  | None | Some "" -> None
  | Some url ->
    let outside =
      String.split_on_char ',' (Option.value ~default:"" (environment "NO_PROXY"))
      |> List.concat_map (String.split_on_char ' ')
      |> List.exists (fun e -> e <> "" && excludes t.host t.port e)
    in
    if outside then None
    else
      (* not with the URL, which may hold a password *)
      let bad why = failed "the proxy of the environment cannot be used: %s" why in
      let has_scheme = Text_fns.find "://" url 0 >= 0 in
      let r = split (if has_scheme then url else "http://" ^ url) in
      if r.scheme <> Some "http" then bad "its URL does not start with http://";
      let address = try target "" { r with path = ""; query = None } with Failed _ -> bad "its URL is not valid" in
      let credentials =
        Option.bind r.authority (fun a ->
            Option.map
              (fun i -> try Url_fns.decode ~lossy:true (String.sub a 0 i) with Url_fns.Bad _ -> bad "its URL is not valid")
              (String.rindex_opt a '@'))
      in
      Some { address; credentials }

let base64 s =
  let digit i = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".[i land 63] in
  let n = String.length s in
  let byte i = if i < n then Char.code s.[i] else 0 in
  String.init ((n + 2) / 3 * 4) (fun k ->
      let i = k / 4 * 3 in
      let v = (byte i lsl 16) lor (byte (i + 1) lsl 8) lor byte (i + 2) in
      if i + (k mod 4) > n then '=' else digit (v lsr (18 - (6 * (k mod 4)))))

let connect_to deadline t =
  connect deadline t.port (try !addresses t.host deadline with Not_found | Unix.Unix_error _ -> [])

(* A tunnel made with CONNECT, for http too. The proxy looks up the host *)
let tunnel fd deadline t credentials =
  let host = if String.contains t.host ':' then "[" ^ t.host ^ "]" else t.host in
  let at = Printf.sprintf "%s:%d" host t.port in
  let auth = match credentials with Some c -> "Proxy-Authorization: Basic " ^ base64 c ^ "\r\n" | None -> "" in
  send fd deadline (Printf.sprintf "CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n" at at auth);
  let r = reader (receive fd deadline) in
  let status, _ = head r in
  if status / 100 <> 2 then failed "the proxy refused the connection: HTTP %d" status;
  if r.pos <> r.stop then bad ()

let open_connection deadline t =
  match proxy_for t with
  | None -> connect_to deadline t
  | Some { address; credentials } ->
    let fd = try connect_to deadline address with Failed m -> failed "the proxy %s:%d: %s" address.host address.port m in
    (try tunnel fd deadline t credentials with e -> Unix.close fd; raise e);
    fd

let once deadline meth t headers body =
  let fd = open_connection deadline t in
  Fun.protect ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ()) @@ fun () ->
  let write, more = if t.https then secured fd deadline t.host else (send fd deadline, receive fd deadline) in
  write (request_text meth t headers body);
  write body;
  response meth (reader more)

(* ---- Http.send ---- *)
let is_token s = s <> "" && String.for_all (fun c -> Url_fns.is_alpha c || Url_fns.is_digit c || String.contains "!#$%&'*+-.^_`|~" c) s

(* a header value is sent in Latin-1 *)
let header (k, v) =
  let skipped = List.mem (String.lowercase_ascii k) restricted in
  if not (skipped || is_token k) then failed "invalid header name: \"%s\"" k;
  let b = Buffer.create (String.length v) in
  if not skipped then
    Cp.iter
      (fun c ->
        if c > 255 || c = 127 || (c < 32 && c <> 9) then failed "invalid header value: \"%s\"" v;
        Buffer.add_char b (Char.chr c))
      v;
  (k, Buffer.contents b)

let time_limit () =
  match Option.bind (Platform.getenv "RANA_HTTP_TIMEOUT_MS") int_of_string_opt with
  | Some ms when ms > 0 -> float_of_int ms /. 1000.
  | _ -> 30.

let send meth url headers body =
  let deadline = Unix.gettimeofday () +. time_limit () in
  match
    check_url url;
    let first = split url in
    if first.scheme <> Some "http" && first.scheme <> Some "https" then failed "not an http or https URL";
    if meth = "CONNECT" then failed "method CONNECT is not supported";
    if not (is_token meth) then failed "illegal method %s" (if meth = "" then "<empty string>" else "\"" ^ meth ^ "\"");
    let headers = List.map header headers in
    let rec go count meth (r : reference) shown headers body =
      let t = target shown r in
      let ((status, hs, _) as res) = once deadline meth t headers body in
      match List.assoc_opt "location" hs with
      | Some l when List.mem status [ 301; 302; 303; 307; 308 ] ->
        if count = 20 then failed "more than 20 redirects";
        check_url l;
        let next = resolve r (split l) in
        let t2 = target l next in
        let headers =
          if (t2.https, t2.host, t2.port) = (t.https, t.host, t.port) then headers
          else List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) [ "authorization"; "cookie" ])) headers
        in
        if (status = 303 && meth <> "HEAD") || ((status = 301 || status = 302) && meth = "POST") then
          go (count + 1) "GET" next l headers ""
        else go (count + 1) meth next l headers body
      | _ -> res
    in
    go 0 meth first url headers body
  with
  | status, hs, body -> Ok (status, List.stable_sort (fun (a, _) (b, _) -> String.compare a b) hs, body)
  | exception Failed m -> Error (url ^ ": " ^ m)
  | exception Timeout -> Error "timeout"
  | exception Unix.Unix_error (e, _, _) -> Error (url ^ ": " ^ Unix.error_message e)
