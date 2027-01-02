(* rana serve: an HTTP/1.1 server. This process does the network, in one loop with select, and never evaluates: each
   request is evaluated in a child process, forked from this one after the program was compiled. So a request that
   computes does not hold up others, one that takes too long can be killed, and the memory of one that failed goes back to
   the system. A child that answered is used again, with the top-level values it has computed; one that failed ends. *)
open Rana
open Cli

let usage =
  "usage: rana serve [--host HOST] [--port PORT] [--timeout SECONDS] [--max-body SIZE] [--max-memory SIZE]\n\
  \                 [--max-children N] [FILE | DIR]"

let receive_seconds = 30.  (* for a whole request, for a connection without one, and for a client to take some of the response *)
let max_head = 1 lsl 18    (* bytes of the headers *)
let max_connections = 600  (* select takes descriptors below 1024 *)
let idle_seconds = 60.     (* after which a child without work ends; one stays *)
let now () = Int64.to_float (!Platform.monotonic_ns ()) /. 1e9

(* f again when a signal interrupts it *)
let rec retry f = try f () with Unix.Unix_error (EINTR, _, _) -> retry f

(* ---- bytes to write as the other side takes them ---- *)
type output = { mutable text : string; mutable sent : int }

let pending o = o.sent < String.length o.text
let add o s = o.text <- (if pending o then String.sub o.text o.sent (String.length o.text - o.sent) ^ s else s); o.sent <- 0

(* false if the other side is gone *)
let write ?(most = 65536) fd o =
  match Unix.write_substring fd o.text o.sent (min most (String.length o.text - o.sent)) with
  | n -> o.sent <- o.sent + n; if not (pending o) then begin o.text <- ""; o.sent <- 0 end; true
  | exception Unix.Unix_error ((EAGAIN | EWOULDBLOCK | EINTR), _, _) -> true

(* ---- a child ---- *)
let blocking_write fd s =
  let b = Bytes.unsafe_of_string s in
  let rec go i = if i < Bytes.length b then go (i + retry (fun () -> Unix.write fd b i (Bytes.length b - i))) in
  go 0

(* Output goes out by whole lines, and the rest when the request ends: the lines of requests that run at once are not
   mixed. The system keeps short writes whole; `lock` is for long ones. Failed writes do not end anything. *)
let line_output lock fd =
  let rest = Buffer.create 256 in
  let put s =
    let locked = match lock with Some l -> (try retry (fun () -> Unix.lockf l F_LOCK 0); true with Unix.Unix_error _ -> false) | None -> false in
    (try blocking_write fd s with Unix.Unix_error _ -> ());
    if locked then Unix.lockf (Option.get lock) F_ULOCK 0
  in
  let flush () = if Buffer.length rest > 0 then begin let s = Buffer.contents rest in Buffer.clear rest; put s end in
  let write s =
    match String.rindex_opt s '\n' with
    | None -> Buffer.add_string rest s
    | Some i -> Buffer.add_substring rest s 0 (i + 1); flush (); Buffer.add_substring rest s (i + 1) (String.length s - i - 1)
  in
  (write, flush)

let log_line (r : Server.request) why = Printf.sprintf "rana serve: %s %s: %s\n" r.meth r.url why

let child fd lock handler timeout =
  List.iter (fun s -> Sys.set_signal s Signal_default) [ Sys.sigint; Sys.sighup ];
  let out, flush_out = line_output lock Unix.stdout and err, flush_err = line_output lock Unix.stderr in
  let flush () = flush_out (); flush_err () in
  (* the parent asks a request that took too long to end, and kills it a second later *)
  Sys.set_signal Sys.sigterm (Signal_handle (fun _ -> flush (); Unix._exit 0));
  Rt.out := out;
  Rt.err := err;
  Rt.read_line := (fun () -> None);
  Rt.read_all := (fun () -> "");
  Rt.args := [];
  let from = Unix.in_channel_of_descr fd in
  let compacted = ref (Gc.quick_stat ()).heap_words in
  let rec serve () =
    match (Marshal.from_channel from : Server.request) with
    | exception _ -> () (* the parent has no more work, or is gone *)
    | request ->
      (* ends this process if the parent was killed and cannot do it *)
      ignore (Unix.alarm (timeout + 10));
      let result = handler request in
      (match result with Error why -> err (log_line request why) | Ok _ -> ());
      flush ();
      ignore (Unix.alarm 0);
      blocking_write fd (Marshal.to_string (Result.to_option result) []);
      if Result.is_ok result then begin
        (* an idle child does not keep what the request needed *)
        if (Gc.quick_stat ()).heap_words > (2 * !compacted) + 8_000_000 then begin
          Gc.compact ();
          compacted := (Gc.quick_stat ()).heap_words
        end;
        serve ()
      end
  in
  (try serve () with _ -> ());
  Unix._exit 0

(* ---- connections ---- *)
type phase =
  | Start | Headers | Sized of int (* bytes of the body to come *)
  | Chunk_size | Chunk of int | Chunk_end | Trailers

type connection = {
  fd : Unix.file_descr;
  input : Buffer.t;
  mutable used : int; (* bytes of input *)
  mutable seen : int; (* without a line feed from `used` on *)
  mutable phase : phase;
  mutable head : int; (* bytes of the headers so far *)
  mutable meth : string;
  mutable url : string;
  mutable http10 : bool;
  mutable fields : (string * string) list; (* reversed *)
  body : Buffer.t;
  reply : output;
  mutable state : state;
  mutable deadline : float;
}

and state =
  | Receiving
  | Waiting       (* for the response *)
  | Replying of bool (* whether the connection stays open *)
  | Draining      (* closing at once could destroy the response on its way, when the client still sends *)
  | Closed

type worker = {
  pid : int;
  pipe : Unix.file_descr;
  order : output;
  answer : Buffer.t;
  mutable job : (connection * Server.request) option;
  mutable until : float; (* the limit of the job; the time to kill it, if ending; else when it became idle *)
  mutable ending : bool;
}

exception Refused of int * string (* an answer without the program *)

let reason = function
  | 200 -> "OK" | 201 -> "Created" | 202 -> "Accepted" | 204 -> "No Content" | 205 -> "Reset Content"
  | 206 -> "Partial Content" | 301 -> "Moved Permanently" | 302 -> "Found" | 303 -> "See Other" | 304 -> "Not Modified"
  | 307 -> "Temporary Redirect" | 308 -> "Permanent Redirect" | 400 -> "Bad Request" | 401 -> "Unauthorized"
  | 403 -> "Forbidden" | 404 -> "Not Found" | 405 -> "Method Not Allowed" | 409 -> "Conflict" | 410 -> "Gone"
  | 413 -> "Payload Too Large" | 415 -> "Unsupported Media Type" | 422 -> "Unprocessable Content"
  | 429 -> "Too Many Requests" | 431 -> "Request Header Fields Too Large" | 500 -> "Internal Server Error"
  | 501 -> "Not Implemented" | 502 -> "Bad Gateway" | 503 -> "Service Unavailable" | 504 -> "Gateway Timeout"
  | 505 -> "HTTP Version Not Supported" | _ -> ""

let date () =
  let t = Unix.gmtime (Unix.time ()) in
  Printf.sprintf "%s, %02d %s %d %02d:%02d:%02d GMT"
    [| "Sun"; "Mon"; "Tue"; "Wed"; "Thu"; "Fri"; "Sat" |].(t.tm_wday)
    t.tm_mday
    [| "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"; "Jul"; "Aug"; "Sep"; "Oct"; "Nov"; "Dec" |].(t.tm_mon)
    (t.tm_year + 1900) t.tm_hour t.tm_min t.tm_sec

let tokens v = List.map (fun s -> String.lowercase_ascii (String.trim s)) (String.split_on_char ',' v)
let values name fields = List.filter_map (fun (k, v) -> if k = name then Some v else None) fields

let reply c ~keep (r : Server.response) =
  let fields =
    List.filter
      (fun (k, _) -> not (List.mem (String.lowercase_ascii k) [ "content-length"; "transfer-encoding"; "date" ]))
      r.fields
  in
  let says what =
    List.exists (fun (k, v) -> String.lowercase_ascii k = "connection" && List.mem what (tokens v)) fields
  in
  let keep = keep && not (says "close") in
  let bodiless = r.status = 204 || r.status = 304 in
  let content = if bodiless || r.status = 205 then "" else r.content in
  let b = Buffer.create (String.length content + 512) in
  Printf.bprintf b "HTTP/1.1 %d %s\r\ndate: %s\r\n" r.status (reason r.status) (date ());
  List.iter (fun (k, v) -> Printf.bprintf b "%s: %s\r\n" k v) fields;
  if not bodiless then Printf.bprintf b "content-length: %d\r\n" (String.length content);
  if (not keep) && not (says "close") then Buffer.add_string b "connection: close\r\n"
  else if c.http10 && keep then Buffer.add_string b "connection: keep-alive\r\n";
  Buffer.add_string b "\r\n";
  if c.meth <> "HEAD" then Buffer.add_string b content;
  add c.reply (Buffer.contents b);
  c.state <- Replying keep;
  c.deadline <- now () +. receive_seconds

let refuse c status =
  reply c ~keep:false
    { status; fields = [ ("content-type", "text/plain; charset=utf-8") ]; content = reason status ^ "\n" }

let bad why = raise (Refused (400, why))

(* ---- reading a request ---- *)
let available c = Buffer.length c.input - c.used

let take c n =
  let s = Buffer.sub c.input c.used n in
  c.used <- c.used + n;
  c.seen <- 0;
  if available c = 0 then begin Buffer.clear c.input; c.used <- 0 end
  else if c.used > 65536 && c.used > available c then begin
    let rest = Buffer.sub c.input c.used (available c) in
    Buffer.clear c.input;
    Buffer.add_string c.input rest;
    c.used <- 0
  end;
  s

(* the next line, without its end; None if it is not there yet *)
let line c =
  let stop = Buffer.length c.input in
  let rec find i = if i >= stop then -1 else if Buffer.nth c.input i = '\n' then i else find (i + 1) in
  let i = find (c.used + c.seen) in
  let length = (if i < 0 then stop else i + 1) - c.used in
  if c.head + length > max_head then raise (Refused (431, "the headers are too long"));
  if i < 0 then begin c.seen <- stop - c.used; None end
  else begin
    let s = take c length in
    c.head <- c.head + length;
    (* a line feed alone could be read in another way by a proxy before this server *)
    if length < 2 || s.[length - 2] <> '\r' then bad "a line does not end with CR LF";
    Some (String.sub s 0 (length - 2))
  end

let first_line c s =
  match String.split_on_char ' ' s with
  | [ meth; target; version ] ->
    if meth = "" || not (String.for_all Server.name_char meth) then bad "invalid method";
    (match version with
    | "HTTP/1.1" -> c.http10 <- false
    | "HTTP/1.0" -> c.http10 <- true
    | _ when String.starts_with ~prefix:"HTTP/" version -> raise (Refused (505, "unknown version of HTTP"))
    | _ -> bad "invalid request line");
    if target = "" || not (String.for_all (fun ch -> ch > ' ' && ch <= '~') target) then bad "invalid URL";
    let target = match String.index_opt target '#' with Some i -> String.sub target 0 i | None -> target in
    (* from a client that takes this server for a proxy: http://HOST/PATH *)
    let path =
      if target <> "" && target.[0] = '/' then target
      else if target = "*" && meth = "OPTIONS" then target
      else
        match Text_fns.find "://" target 0 with
        | i when i > 0 -> (
          let rest = String.sub target (i + 3) (String.length target - i - 3) in
          let cut = ref 0 in
          while !cut < String.length rest && rest.[!cut] <> '/' && rest.[!cut] <> '?' do incr cut done;
          match String.sub rest !cut (String.length rest - !cut) with
          | p when p <> "" && p.[0] = '/' -> p
          | p -> "/" ^ p)
        | _ -> bad "invalid URL"
    in
    c.meth <- meth;
    c.url <- path
  | _ -> bad "invalid request line"

let header c s =
  match String.index_opt s ':' with
  | Some i when i > 0 && String.for_all Server.name_char (String.sub s 0 i) ->
    let v = String.trim (String.sub s (i + 1) (String.length s - i - 1)) in
    if String.exists (fun ch -> (ch < ' ' && ch <> '\t') || ch = '\127') v then bad "invalid header";
    c.fields <- (String.lowercase_ascii (String.sub s 0 i), Http_client.latin1 v) :: c.fields
  | _ -> bad "invalid header"

let too_large () = raise (Refused (413, ""))

(* after the headers: how the body comes *)
let body_phase c max_body =
  if (not c.http10) && List.length (values "host" c.fields) <> 1 then bad "the header host is missing or repeated";
  let phase =
    match (values "transfer-encoding" c.fields, List.sort_uniq compare (values "content-length" c.fields)) with
    | [], [] -> Sized 0
    | [], [ n ] ->
      if n = "" || not (String.for_all (fun ch -> ch >= '0' && ch <= '9') n) then bad "invalid content-length";
      (match int_of_string_opt n with Some n when max_body = 0. || float_of_int n <= max_body -> Sized n | _ -> too_large ())
    | [ t ], [] when not c.http10 ->
      if String.lowercase_ascii t <> "chunked" then raise (Refused (501, "unknown transfer-encoding"));
      Chunk_size
    | _ -> bad "the length of the body is not clear"
  in
  if phase <> Sized 0 && List.exists (fun v -> String.lowercase_ascii v = "100-continue") (values "expect" c.fields) then
    add c.reply "HTTP/1.1 100 Continue\r\n\r\n";
  c.phase <- phase

(* reads what is there; true when the request is complete *)
let rec receive c max_body =
  let check n = if max_body > 0. && float_of_int (Buffer.length c.body + n) > max_body then too_large () in
  let lines f = match line c with None -> false | Some s -> f s; receive c max_body in
  match c.phase with
  | Start -> lines (fun s -> if s <> "" then begin first_line c s; c.phase <- Headers end)
  | Headers -> lines (fun s -> if s = "" then body_phase c max_body else header c s)
  | Sized 0 -> true
  | (Sized n | Chunk n) when available c > 0 ->
    let m = min n (available c) in
    Buffer.add_string c.body (take c m);
    c.phase <- (match c.phase with Sized _ -> Sized (n - m) | _ -> if n = m then Chunk_end else Chunk (n - m));
    receive c max_body
  | Sized _ | Chunk _ -> false
  | Chunk_size ->
    lines (fun s ->
        let size = String.trim (List.hd (String.split_on_char ';' s)) in
        let hex = function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false in
        if size = "" || String.length size > 12 || not (String.for_all hex size) then bad "invalid chunk";
        let n = int_of_string ("0x" ^ size) in
        check n;
        c.phase <- (if n = 0 then Trailers else Chunk n))
  | Chunk_end -> lines (fun s -> if s <> "" then bad "invalid chunk"; c.phase <- Chunk_size)
  | Trailers -> lines (fun s -> if s = "" then c.phase <- Sized 0)

let next_request c =
  c.phase <- Start;
  c.head <- 0;
  c.meth <- "";
  c.url <- "";
  c.fields <- [];
  Buffer.reset c.body;
  c.state <- Receiving;
  c.deadline <- now () +. receive_seconds

(* ---- the server ---- *)
(* with the connections, as many files as Unix.select takes (1024) have room for *)
let most_children = 256

type options = { host : string; port : int; timeout : int; max_body : float; max_children : int }

let run o handler =
  let cannot why = cli_error "E0811" (Printf.sprintf "cannot listen on %s:%d: %s" o.host o.port why) in
  let listening =
    match Unix.getaddrinfo o.host (string_of_int o.port) [ AI_SOCKTYPE SOCK_STREAM; AI_PASSIVE ] with
    | [] -> cannot "the host name cannot be resolved"
    | a :: _ -> (
      try
        let s = Unix.socket ~cloexec:true a.ai_family SOCK_STREAM 0 in
        Unix.setsockopt s SO_REUSEADDR true;
        Unix.bind s a.ai_addr;
        Unix.listen s 1024;
        Unix.set_nonblock s;
        s
      with Unix.Unix_error (e, _, _) -> cannot (Unix.error_message e))
  in
  let port = match Unix.getsockname listening with ADDR_INET (_, p) -> p | ADDR_UNIX _ -> o.port in
  let lock =
    try
      let name = Filename.temp_file "rana" ".lock" in
      let fd = Unix.openfile name [ O_RDWR; O_CLOEXEC ] 0 in
      Sys.remove name;
      Some fd
    with Sys_error _ | Unix.Unix_error _ -> None
  in
  let connections = ref [] and workers = ref [] and queue = Queue.create () in
  let log = { text = ""; sent = 0 } in
  (* a reader of standard error that stops must not stop the server *)
  let say s = if String.length log.text - log.sent < 1_000_000 then add log s in
  let request c : Server.request = { meth = c.meth; url = c.url; headers = List.rev c.fields; body = Buffer.contents c.body } in
  let say_of c why = say (Printf.sprintf "rana serve: %s %s: %s\n" c.meth c.url why) in
  let close c =
    if c.state <> Closed then begin
      c.state <- Closed;
      try Unix.close c.fd with Unix.Unix_error _ -> ()
    end
  in
  let keeps c =
    let says what = List.exists (fun v -> List.mem what (tokens v)) (values "connection" c.fields) in
    if c.http10 then says "keep-alive" else not (says "close")
  in
  let failed c = reply c ~keep:(keeps c) { status = 500; fields = [ ("content-type", "text/plain; charset=utf-8") ]; content = reason 500 ^ "\n" } in
  let timed_out c =
    say_of c (Diag.render_runtime "R0015" (Printf.sprintf "the request timed out after %d seconds" o.timeout));
    failed c
  in
  let signal w s = try Unix.kill w.pid s with Unix.Unix_error _ -> () in
  let fork () =
    let ours, theirs = Unix.socketpair ~cloexec:true PF_UNIX SOCK_STREAM 0 in
    match Unix.fork () with
    | 0 ->
      Unix.close listening;
      Unix.close ours;
      List.iter (fun c -> if c.state <> Closed then Unix.close c.fd) !connections;
      List.iter (fun w -> Unix.close w.pipe) !workers;
      connections := [];
      workers := [];
      Queue.clear queue;
      child theirs lock handler o.timeout
    | pid ->
      Unix.close theirs;
      Unix.set_nonblock ours;
      let w = { pid; pipe = ours; order = { text = ""; sent = 0 }; answer = Buffer.create 1024; job = None; until = 0.; ending = false } in
      workers := w :: !workers;
      w
    | exception e -> Unix.close ours; Unix.close theirs; raise e
  in
  let give w c =
    let r = request c in
    Buffer.reset c.body;
    w.job <- Some (c, r);
    w.until <- now () +. float_of_int o.timeout;
    c.deadline <- infinity;
    add w.order (Marshal.to_string r [])
  in
  let rec dispatch () =
    match Queue.peek_opt queue with
    | None -> ()
    | Some c when c.state <> Waiting -> ignore (Queue.pop queue); dispatch ()
    | Some c -> (
      (* the one that was busy last, so that the others can end *)
      let idle = List.filter (fun w -> w.job = None && not w.ending) !workers in
      let latest = List.fold_left (fun a w -> match a with Some b when b.until >= w.until -> a | _ -> Some w) None idle in
      match latest with
      | Some w -> ignore (Queue.pop queue); give w c; dispatch ()
      | None when List.length !workers < o.max_children -> (
        match fork () with
        | w -> ignore (Queue.pop queue); give w c; dispatch ()
        | exception Unix.Unix_error (e, _, _) ->
          if !workers = [] then begin
            ignore (Queue.pop queue);
            say_of c ("a process cannot be started: " ^ Unix.error_message e);
            failed c;
            dispatch ()
          end)
      | None -> ())
  in
  let advance c =
    match receive c o.max_body with
    | true ->
      c.state <- Waiting;
      c.deadline <- now () +. float_of_int o.timeout;
      Queue.push c queue
    | false -> ()
    | exception Refused (status, _) -> refuse c status
  in
  let incomplete c why =
    if c.meth <> "" then
      say_of c
        (Printf.sprintf
           "the request did not come in whole (the client stopped sending, or it took longer than %.0f seconds): %s"
           receive_seconds why);
    close c
  in
  let chunk = Bytes.create 65536 in
  let read_client c =
    match Unix.read c.fd chunk 0 65536 with
    | exception Unix.Unix_error ((EAGAIN | EWOULDBLOCK | EINTR), _, _) -> ()
    | exception Unix.Unix_error (e, _, _) -> if c.state = Receiving then incomplete c (Unix.error_message e) else close c
    | 0 -> if c.state = Receiving then incomplete c "the connection was closed" else close c
    | _ when c.state = Draining -> ()
    | n ->
      (* the time for the request starts with its first byte *)
      if c.phase = Start && available c = 0 then c.deadline <- now () +. receive_seconds;
      Buffer.add_subbytes c.input chunk 0 n;
      advance c
  in
  let write_client c =
    match write c.fd c.reply with
    | exception Unix.Unix_error (e, _, _) ->
      say_of c ("the connection failed while writing the response: " ^ Unix.error_message e);
      close c
    | _ -> (
      match c.state with
      | Replying _ when pending c.reply -> c.deadline <- now () +. receive_seconds
      | Replying true ->
        next_request c;
        if available c > 0 then advance c
      | Replying false -> (
        c.state <- Draining;
        c.deadline <- now () +. 2.;
        try Unix.shutdown c.fd SHUTDOWN_SEND with Unix.Unix_error _ -> close c)
      | _ -> ())
  in
  let gone w =
    Unix.close w.pipe;
    workers := List.filter (fun x -> x != w) !workers;
    let _, status = retry (fun () -> Unix.waitpid [] w.pid) in
    match w.job with
    | Some (c, _) ->
      let how = match status with WEXITED n -> Printf.sprintf "ended with the exit code %d" n | WSIGNALED n | WSTOPPED n -> "was ended by " ^ Sys.signal_to_string n in
      say_of c ("the process of the request " ^ how);
      failed c
    | None -> ()
  in
  let read_worker w =
    match Unix.read w.pipe chunk 0 65536 with
    | exception Unix.Unix_error ((EAGAIN | EWOULDBLOCK | EINTR), _, _) -> ()
    | 0 | (exception Unix.Unix_error _) -> gone w
    | n -> (
      Buffer.add_subbytes w.answer chunk 0 n;
      let size = Buffer.length w.answer in
      if size >= Marshal.header_size then
        let head = Bytes.of_string (Buffer.sub w.answer 0 Marshal.header_size) in
        if size >= Marshal.total_size head 0 then begin
          let answer : Server.response option = Marshal.from_string (Buffer.contents w.answer) 0 in
          Buffer.reset w.answer;
          let job = w.job in
          w.job <- None;
          w.until <- now ();
          if answer = None then begin w.ending <- true; w.until <- now () +. 1. end;
          match job with
          | None -> () (* too late *)
          | Some (c, _) -> ( match answer with Some r -> reply c ~keep:(keeps c) r | None -> failed c)
        end)
  in
  let write_worker w = try ignore (write w.pipe w.order) with Unix.Unix_error _ -> () (* its end is read *) in
  let accept_after = ref 0. in
  let rec accept () =
    if List.length !connections < max_connections then
      match Unix.accept ~cloexec:true listening with
      | fd, _ ->
        Unix.set_nonblock fd;
        (try Unix.setsockopt fd TCP_NODELAY true with Unix.Unix_error _ -> ());
        let c =
          { fd; input = Buffer.create 1024; used = 0; seen = 0; phase = Start; head = 0; meth = ""; url = ""; http10 = false;
            fields = []; body = Buffer.create 16; reply = { text = ""; sent = 0 }; state = Receiving;
            deadline = now () +. receive_seconds }
        in
        connections := c :: !connections;
        accept ()
      | exception Unix.Unix_error ((EMFILE | ENFILE | ENOBUFS | ENOMEM), _, _) -> accept_after := now () +. 0.1
      | exception Unix.Unix_error _ -> ()
  in
  let expire t =
    List.iter
      (fun c ->
        if t >= c.deadline then
          match c.state with
          | Receiving -> incomplete c "the time is over"
          | Waiting -> timed_out c (* no process was free *)
          | Replying _ -> say_of c "the connection failed while writing the response: the client does not read it"; close c
          | Draining | Closed -> close c)
      !connections;
    let idle = List.length (List.filter (fun w -> w.job = None && not w.ending) !workers) in
    List.iter
      (fun w ->
        if w.ending then begin if t >= w.until then begin signal w Sys.sigkill; w.until <- infinity end end
        else
          match w.job with
          | Some (c, _) when t >= w.until ->
            timed_out c;
            w.job <- None;
            w.ending <- true;
            w.until <- t +. 1.;
            signal w Sys.sigterm
          | None when idle > 1 && t >= w.until +. idle_seconds -> w.ending <- true; signal w Sys.sigterm; w.until <- t +. 1.
          | _ -> ())
      !workers
  in
  let stop s = 
    Sys.set_signal s
      (Signal_handle
         (fun _ ->
           List.iter (fun w -> signal w Sys.sigkill) !workers;
           Sys.set_signal s Signal_default;
           Unix.kill (Unix.getpid ()) s))
  in
  List.iter stop [ Sys.sigint; Sys.sigterm; Sys.sighup ];
  let shown = if String.contains o.host ':' then "[" ^ o.host ^ "]" else o.host in
  say (Printf.sprintf "rana serve: listening on http://%s:%d (Ctrl-C to stop)\n" shown port);
  while true do
    let t = now () in
    let next = List.fold_left (fun a c -> Float.min a c.deadline) infinity !connections in
    let next =
      List.fold_left
        (fun a w ->
          Float.min a (if w.job = None && not w.ending then w.until +. idle_seconds +. 0.01 else w.until))
        next (match !workers with [ { job = None; ending = false; _ } ] -> [] | l -> l)
    in
    let accepting = t >= !accept_after in
    let next = if accepting then next else Float.min next !accept_after in
    let reads =
      List.filter_map (fun c -> if c.state = Receiving || c.state = Draining then Some c.fd else None) !connections
      @ List.map (fun w -> w.pipe) !workers
    in
    let writes =
      List.filter_map (fun c -> if c.state <> Closed && pending c.reply then Some c.fd else None) !connections
      @ List.filter_map (fun w -> if pending w.order then Some w.pipe else None) !workers
    in
    let reads = if accepting && List.length !connections < max_connections then listening :: reads else reads in
    let writes = if pending log then Unix.stderr :: writes else writes in
    let wait = if next = infinity then -1. else Float.max 0. (next -. t) in
    (match Unix.select reads writes [] wait with
    | exception Unix.Unix_error (EINTR, _, _) -> ()
    | rs, ws, _ ->
      (* 4096 bytes are what a pipe that can be written to takes without waiting *)
      if List.mem Unix.stderr ws && pending log then (try ignore (write ~most:4096 Unix.stderr log) with Unix.Unix_error _ -> log.text <- ""; log.sent <- 0);
      List.iter (fun w -> if List.mem w.pipe ws then write_worker w) !workers;
      List.iter (fun w -> if List.mem w.pipe rs then read_worker w) !workers;
      List.iter (fun c -> if c.state <> Closed && List.mem c.fd ws then write_client c) !connections;
      List.iter (fun c -> if (c.state = Receiving || c.state = Draining) && List.mem c.fd rs then read_client c) !connections;
      if List.mem listening rs then accept ());
    expire (now ());
    dispatch ();
    connections := List.filter (fun c -> c.state <> Closed) !connections
  done

let main args =
  let o =
    ref
      { host = "127.0.0.1"; port = 8080; timeout = 60; max_body = 10485760.;
        max_children = min most_children (max 32 (Domain.recommended_domain_count () * 8)) } in
  let number s most = if s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s then Option.bind (int_of_string_opt s) (fun n -> if n <= most then Some n else None) else None in
  let memory = ref None in
  let rec options = function
    | ("-h" | "--help") :: _ -> errln usage; exit 0
    | "--host" :: host :: r -> o := { !o with host }; options r
    | "--port" :: p :: r -> (
      match number p 65535 with
      | Some port -> o := { !o with port }; options r
      | None -> cli_error "E0810" (Printf.sprintf "invalid port: %s (a whole number from 0 to 65535)" p))
    | "--timeout" :: s :: r -> (
      match number s 0x7fffffff with
      | Some timeout when timeout > 0 -> o := { !o with timeout }; options r
      | _ -> cli_error "E0817" (Printf.sprintf "invalid timeout: %s (a positive whole number of seconds)" s))
    | "--max-body" :: v :: r -> (
      match parse_size ~least:1L v with
      | Some max_body -> o := { !o with max_body }; options r
      | None ->
        cli_error "E0818"
          (Printf.sprintf
             "invalid value for --max-body: %s (write a positive whole number with optional unit K, M or G, such as \
              10M, or `none` for no limit)"
             v))
    | "--max-memory" :: v :: r -> (
      match parse_size v with
      | Some n -> memory := Some n; options r
      | None -> cli_error "E0802" (invalid_size "--max-memory" v))
    | "--max-children" :: n :: r -> (
      match number n most_children with
      | Some max_children when max_children > 0 -> o := { !o with max_children }; options r
      | _ -> cli_error "E0819" (Printf.sprintf "invalid value for --max-children: %s (a whole number from 1 to %d)" n most_children))
    | r -> r
  in
  let rest = options args in
  Rt.max_memory := (match !memory with Some n -> n | None -> memory_from_env ());
  let target =
    match rest with
    | [] -> None
    | a :: _ when String.starts_with ~prefix:"-" a -> cli_error ~usage "E0801" ("unknown option: " ^ a)
    | [ f ] -> Some f
    | _ -> cli_error ~usage "E0815" "rana serve takes one FILE or DIR"
  in
  let sources, base = sources_of ~usage target in
  let handler =
    try
      let l = Driver.load sources base Serve in
      List.iter (fun w -> errln (Diag.render_warn w)) l.warnings;
      Server.handle (Driver.entry l)
    with Diag.Error e ->
      List.iter (fun w -> errln (Diag.render_warn w)) e.warnings;
      errln (Diag.render_err e);
      exit 2
  in
  (* the children share the pages of this heap as long as nobody writes to them *)
  Gc.compact ();
  run !o handler
