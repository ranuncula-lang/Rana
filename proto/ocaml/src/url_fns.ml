(* URLs: reading a URI reference of RFC 3986 into `Url.Url` and writing it back, and percent-encoding. The scheme and
   the host are lower-cased, the path and the fragment stay encoded, the query is decoded. Characters outside ASCII are
   read as their UTF-8 bytes percent-encoded, except in the host, where they are InvalidUrl. *)
exception Bad of string

let bad m = raise (Bad m)
let is_alpha c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
let is_digit = Numlit.is_dec
let is_hex = Numlit.is_hex
let is_unreserved c = is_alpha c || is_digit c || c = '-' || c = '.' || c = '_' || c = '~'
let is_sub_delim c = String.contains "!$&'()*+,;=" c
let is_pchar c = is_unreserved c || is_sub_delim c || c = ':' || c = '@'
let is_scheme c = is_alpha c || is_digit c || c = '+' || c = '-' || c = '.'
let forall = Lexer.string_forall
let ascii = forall (fun c -> c < '\x80')
let from s i = String.sub s i (String.length s - i)
let quote = Text_fns.quote

(* a character in a message: 'x', or U+XXXX for one that cannot be seen *)
let what s i =
  let c = Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar s i)) in
  if c <= 0x20 || c = 0x7f || (c >= 0x80 && c <= 0x9f) then Printf.sprintf "U+%04X" c else "'" ^ Cp.str c ^ "'"

let encoded s i = i + 2 < String.length s && is_hex s.[i + 1] && is_hex s.[i + 2]
let bad_percent s i = "invalid percent-encoding " ^ quote (String.sub s i (min 3 (String.length s - i)))

let check s where ok =
  let rec go i =
    if i < String.length s then
      if s.[i] = '%' then if encoded s i then go (i + 3) else bad (bad_percent s i ^ " in the " ^ where)
      else if ok s.[i] then go (i + 1)
      else bad (Printf.sprintf "the character %s cannot be in the %s" (what s i) where)
  in
  go 0

(* %XX as bytes; the bytes must be UTF-8, or with lossy each invalid part becomes U+FFFD *)
let decode ?(plus = false) ?(lossy = false) s =
  let b = Buffer.create (String.length s) in
  let rec go i =
    if i < String.length s then
      if s.[i] = '%' then begin
        if not (encoded s i) then bad (bad_percent s i);
        Buffer.add_char b (Char.chr ((Numlit.digit s.[i + 1] * 16) + Numlit.digit s.[i + 2]));
        go (i + 3)
      end
      else begin Buffer.add_char b (if plus && s.[i] = '+' then ' ' else s.[i]); go (i + 1) end
  in
  go 0;
  let r = Buffer.contents b in
  if lossy then Cp.decode_lossy r
  else if Platform.valid r then r
  else bad ("the decoded bytes of " ^ quote s ^ " are not UTF-8")

(* the bytes of the characters that keep does not allow as %XX *)
let encode_with keep s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c -> if c < '\x80' && keep c then Buffer.add_char b c else Buffer.add_string b (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents b

let encode = encode_with is_unreserved

let find_from s i f =
  let n = String.length s in
  let rec go i = if i >= n then None else if f s.[i] then Some i else go (i + 1) in
  go i

(* the part after the scheme with the characters outside ASCII percent-encoded *)
let ascii_outside_host rest =
  if String.starts_with ~prefix:"//" rest then begin
    let stop = Option.value ~default:(String.length rest) (find_from rest 2 (fun c -> c = '/' || c = '?' || c = '#')) in
    let auth = String.sub rest 2 (stop - 2) in
    if not (ascii auth) then begin
      let last c = Option.value ~default:(-1) (String.rindex_opt auth c) in
      let c = last ':' in
      let host, port = if c > last ']' then (String.sub auth 0 c, Some (from auth (c + 1))) else (auth, None) in
      if not (ascii host) then
        bad ("the host " ^ quote host ^ " has characters outside ASCII: write it in punycode (xn--...)");
      Option.iter (fun p -> bad ("the port " ^ quote p ^ " is not a number")) port
    end
  end;
  encode_with (fun _ -> true) rest

let lower_host h =
  let n = String.length h in
  let b = Buffer.create n in
  let rec go i =
    if i < n then
      if h.[i] = '%' && i + 2 < n then begin Buffer.add_string b (String.uppercase_ascii (String.sub h i 3)); go (i + 3) end
      else begin Buffer.add_char b (Char.lowercase_ascii h.[i]); go (i + 1) end
  in
  go 0;
  Buffer.contents b

(* ---- IP literals ---- *)
let dec_octet s =
  s <> "" && String.length s <= 3 && forall is_digit s && (String.length s = 1 || s.[0] <> '0')
  && int_of_string ("0u" ^ s) <= 255

let ipv4 s = let ps = String.split_on_char '.' s in List.length ps = 4 && List.for_all dec_octet ps
let h16 s = s <> "" && String.length s <= 4 && forall is_hex s

let ipv6 s =
  (* the number of 16-bit pieces *)
  let groups part =
    if part = "" then Some 0
    else
      match List.rev (String.split_on_char ':' part) with
      | last :: init when List.for_all h16 init ->
        if h16 last then Some (List.length init + 1) else if ipv4 last then Some (List.length init + 2) else None
      | _ -> None
  in
  match Text_fns.find "::" s 0 with
  | -1 -> groups s = Some 8
  | k -> (
    let a = String.sub s 0 k and b = from s (k + 2) in
    Text_fns.find "::" b 0 < 0
    && (a = "" || List.for_all h16 (String.split_on_char ':' a))
    && match (groups a, groups b) with Some x, Some y -> x + y <= 7 | _ -> false)

let ipv_future s =
  match String.index_opt s '.' with
  | Some dot ->
    String.length s > 3 && (s.[0] = 'v' || s.[0] = 'V') && dot > 1
    && forall is_hex (String.sub s 1 (dot - 1))
    && dot + 1 < String.length s
    && forall (fun c -> is_unreserved c || is_sub_delim c || c = ':') (from s (dot + 1))
  | None -> false

(* ---- reading ---- *)
type parts = {
  scheme : string; host : string; port : string option; path : string;
  query : (string * string) list; fragment : string option;
}

(* the host and the digits of the port *)
let authority a =
  if String.contains a '@' then bad "user information (user@host) is not supported";
  let host, port =
    if a <> "" && a.[0] = '[' then
      match String.index_opt a ']' with
      | None -> bad ("the IP literal " ^ quote a ^ " is not closed with ']'")
      | Some close ->
        let lit = String.sub a 1 (close - 1) and host = String.sub a 0 (close + 1) in
        if not (ipv6 lit || ipv_future lit) then bad ("invalid IP literal " ^ quote host);
        let after = from a (close + 1) in
        if after = "" then (host, None)
        else if after.[0] <> ':' then bad (Printf.sprintf "the character %s cannot follow an IP literal" (what after 0))
        else (host, Some (from after 1))
    else
      match String.rindex_opt a ':' with None -> (a, None) | Some k -> (String.sub a 0 k, Some (from a (k + 1)))
  in
  if not (host <> "" && host.[0] = '[') then check host "host" (fun c -> is_unreserved c || is_sub_delim c);
  Option.iter (fun p -> if not (forall is_digit p) then bad ("the port " ^ quote p ^ " is not a number")) port;
  (lower_host host, match port with Some "" -> None | p -> p)

let cut s c = match String.index_opt s c with None -> (s, None) | Some k -> (String.sub s 0 k, Some (from s (k + 1)))

let parse s =
  (* the scheme: what comes before the first ':' if no '/', '?' or '#' comes before it *)
  let scheme, rest =
    match find_from s 0 (fun c -> c = ':' || c = '/' || c = '?' || c = '#') with
    | Some k when s.[k] = ':' ->
      let sc = String.sub s 0 k in
      if sc = "" then bad "a URL cannot start with ':'";
      if not (is_alpha sc.[0] && forall is_scheme sc) then bad ("invalid scheme " ^ quote sc);
      (String.lowercase_ascii sc, ascii_outside_host (from s (k + 1)))
    | _ -> ("", ascii_outside_host s)
  in
  let before, fragment = cut rest '#' in
  let hier, query = cut before '?' in
  let host, port, path =
    if String.starts_with ~prefix:"//" hier then begin
      let stop = Option.value ~default:(String.length hier) (String.index_from_opt hier 2 '/') in
      let h, p = authority (String.sub hier 2 (stop - 2)) in
      (h, p, from hier stop)
    end
    else ("", None, hier)
  in
  check path "path" (fun c -> is_pchar c || c = '/');
  let more c = is_pchar c || c = '/' || c = '?' in
  Option.iter (fun q -> check q "query" more) query;
  Option.iter (fun f -> check f "fragment" more) fragment;
  let dec = decode ~plus:true ~lossy:true in
  let query =
    List.filter (( <> ) "") (match query with None -> [] | Some q -> String.split_on_char '&' q)
    |> List.map (fun kv -> let k, v = cut kv '=' in (dec k, match v with None -> "" | Some v -> dec v))
  in
  { scheme; host; port; path; query; fragment }

(* ---- writing ---- *)
let encode_host host =
  let n = String.length host in
  if n >= 2 && host.[0] = '[' && host.[n - 1] = ']' && let lit = String.sub host 1 (n - 2) in ipv6 lit || ipv_future lit
  then host
  else begin
    let b = Buffer.create n in
    let rec go i =
      if i < n then
        if host.[i] = '%' && encoded host i then begin Buffer.add_string b (String.sub host i 3); go (i + 3) end
        else begin
          Buffer.add_string b (encode_with (fun c -> is_unreserved c || is_sub_delim c) (String.make 1 host.[i]));
          go (i + 1)
        end
    in
    go 0;
    Buffer.contents b
  end

let encode_scheme s =
  if s = "" || (is_alpha s.[0] && forall is_scheme s) then s else encode_with is_scheme s

let write u =
  let path = encode_with (fun c -> is_pchar c || c = '/' || c = '%') u.path in
  String.concat ""
    [
      (if u.scheme <> "" then encode_scheme u.scheme ^ ":" else "");
      (if u.host <> "" || u.port <> None then
         "//" ^ encode_host u.host
         ^ (match u.port with Some p -> ":" ^ p | None -> "")
         ^ if path <> "" && path.[0] <> '/' then "/" else ""
       else if String.starts_with ~prefix:"//" path then "//" (* an empty authority *)
       else if u.scheme = "" && String.contains (fst (cut path '/')) ':' then "./"
       else "");
      path;
      (if u.query = [] then ""
       else "?" ^ String.concat "&" (List.map (fun (k, v) -> encode k ^ "=" ^ encode v) u.query));
      (match u.fragment with
      | None -> ""
      | Some f -> "#" ^ encode_with (fun c -> is_pchar c || c = '/' || c = '?' || c = '%') f);
    ]

(* the parts of a path between '/', each decoded (one that cannot be decoded stays as it is) *)
let segments path =
  List.map (fun s -> try decode s with Bad _ -> s) (List.filter (( <> ) "") (String.split_on_char '/' path))
