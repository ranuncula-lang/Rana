(* the files and clocks of Rana_host.Wasi in the WASI program: calls of its host. The host may give the program more
   folders than an extension may see, `/` for example: Rana_host.Wasi keeps the extension in the current one. *)
open Rana_host.Wasi

external alloc : int -> int = "rana_wasi_alloc"
external put : int -> string -> unit = "rana_wasi_put"
external get : int -> int -> string = "rana_wasi_get"
external resolve : string -> int -> int = "rana_wasi_resolve"
external buffered : in_channel -> int = "rana_wasi_buffered"
external host : int -> int -> int = "rana_wasi_call"

(* memory for the calls: 128 bytes for arguments, 128 for results, two names and data *)
let longest = 4096
let room = 65536
let args = lazy (alloc (256 + (2 * longest) + room))
let results = lazy (Lazy.force args + 128)
let name_a = lazy (Lazy.force args + 256)
let name_b = lazy (Lazy.force name_a + longest)
let data = lazy (Lazy.force name_b + longest)

(* the order is that of host.wat *)
type call =
  | Path_open | Fd_close | Fd_filestat_get | Path_filestat_get | Path_readlink | Path_create_directory | Path_remove_directory
  | Path_unlink_file | Path_rename | Path_link | Path_symlink | Fd_filestat_set_times | Path_filestat_set_times | Fd_readdir
  | Fd_read | Fd_write | Fd_seek | Fd_filestat_set_size | Fd_sync | Clock_time_get | Clock_res_get | Poll_oneoff | Environ_sizes_get | Environ_get
external index : call -> int = "%identity"

let call64 f l =
  let b = Buffer.create 72 in
  List.iter (Buffer.add_int64_le b) l;
  put (Lazy.force args) (Buffer.contents b);
  match host (index f) (Lazy.force args) with 0 -> () | e -> fail e
let n = Int64.of_int
let call f l = call64 f (List.map n l)

(* name, in memory; its length is the argument after its address *)
let text at s = if String.length s > longest then fail nametoolong; put (Lazy.force at) s; Lazy.force at
let result_int () = Int32.to_int (String.get_int32_le (get (Lazy.force results) 4) 0)
let result_int64 () = String.get_int64_le (get (Lazy.force results) 8) 0
let out () = Lazy.force results

let open_at fd address length ~oflags ~fdflags ~access =
  let rights = (if access = read_only || access = read_write then file_reads else 0) lor if access >= write_only then file_writes else 0 in
  let base, inheriting = 
    (* without the right 0, fd_datasync: node:wasi opens what has it for writing, which a folder cannot be *)
    if oflags land 2 <> 0 then (folder_rights land lnot 1, folder_rights lor file_rights) else (rights, rights)
  in
  call Path_open [ fd; 0; address; length; oflags; base; inheriting; fdflags; out () ];
  result_int ()
let open_ fd name ~oflags ~fdflags ~access = open_at fd (text name_a name) (String.length name) ~oflags ~fdflags ~access
let here () =
  let fd = resolve "." (out ()) in
  if fd < 0 then fail noent;
  let s = get (out ()) 8 in
  let i k = Int32.to_int (String.get_int32_le s k) in
  open_at fd (i 0) (i 4) ~oflags:2 ~fdflags:0 ~access:read_only
let close fd = call Fd_close [ fd ]
let stat fd name =
  if name = "" then call Fd_filestat_get [ fd; out () ] else call Path_filestat_get [ fd; 0; text name_a name; String.length name; out () ];
  get (out ()) 64
let readlink fd name =
  let at = text name_a name in
  call Path_readlink [ fd; at; String.length name; Lazy.force data; room; out () ];
  get (Lazy.force data) (result_int ())
let on f fd name = call f [ fd; text name_a name; String.length name ]
let mkdir = on Path_create_directory
let unlink fd name ~folder = on (if folder then Path_remove_directory else Path_unlink_file) fd name
let rename fd a into b = let p = text name_a a in call Path_rename [ fd; p; String.length a; into; text name_b b; String.length b ]
let link fd a into b = let p = text name_a a in call Path_link [ fd; 0; p; String.length a; into; text name_b b; String.length b ]
let symlink target fd name =
  let p = text name_a target in
  call Path_symlink [ p; String.length target; fd; text name_b name; String.length name ]
let utimes fd name a m =
  let flag v set now = if v = -1L then now else if v = -2L then 0 else set in
  let flags = n (flag a 1 2 lor flag m 4 8) and a = max 0L a and m = max 0L m in
  if name = "" then call64 Fd_filestat_set_times [ n fd; a; m; flags ]
  else call64 Path_filestat_set_times [ n fd; 0L; n (text name_a name); n (String.length name); a; m; flags ]

let entries fd =
  let rec from cookie l =
    call64 Fd_readdir [ n fd; n (Lazy.force data); n room; cookie; n (out ()) ];
    let used = result_int () in
    let s = get (Lazy.force data) used in
    let rec parse i cookie l =
      let length = if i + 24 > used then max_int else Int32.to_int (String.get_int32_le s (i + 16)) in
      if length > used - i - 24 then (cookie, l)
      else parse (i + 24 + length) (String.get_int64_le s i) ((String.sub s (i + 24) length, String.get_int64_le s (i + 8), Char.code s.[i + 20]) :: l)
    in
    let next, l = parse 0 cookie l in
    if used < room || next = cookie then l else from next l
  in
  from 0L []

(* one piece of memory, as a list of them *)
let piece length =
  let b = Bytes.create 8 in
  Bytes.set_int32_le b 0 (Int32.of_int (Lazy.force data));
  Bytes.set_int32_le b 4 (Int32.of_int length);
  put (out () + 8) (Bytes.to_string b);
  out () + 8
let read fd b length =
  call Fd_read [ fd; piece (min room length); 1; out () ];
  let got = result_int () in
  Bytes.blit_string (get (Lazy.force data) got) 0 b 0 got;
  got
let rec write fd s =
  let length = min room (String.length s) in
  put (Lazy.force data) (if length = String.length s then s else String.sub s 0 length);
  call Fd_write [ fd; piece length; 1; out () ];
  let k = result_int () in
  if k < String.length s then if k = 0 then fail io else write fd (String.sub s k (String.length s - k))
let seek fd by how = call64 Fd_seek [ n fd; by; n how; n (out ()) ]; result_int64 ()
let truncate fd size = call64 Fd_filestat_set_size [ n fd; size ]
let sync fd = call Fd_sync [ fd ]
let clock id resolution = (if resolution then call Clock_res_get [ id; out () ] else call Clock_time_get [ id; 1; out () ]); result_int64 ()

let wait ~input ns =
  let subscription kind set = let b = Bytes.make 48 '\000' in Bytes.set_uint8 b 0 kind; Bytes.set_uint8 b 8 kind; set b; Bytes.to_string b in
  (* 0, the kind of a clock, and 1, that of reading, are also the numbers that the events carry *)
  let all =
    (if ns < 0L then [] else [ subscription 0 (fun b -> Bytes.set_int32_le b 16 1l; Bytes.set_int64_le b 24 ns) ])
    @ if input then [ subscription 1 ignore ] else []
  in
  put (Lazy.force data) (String.concat "" all);
  let events = Lazy.force data + 96 in
  call Poll_oneoff [ Lazy.force data; events; List.length all; out () ];
  let got = get events (32 * result_int ()) in
  List.exists (fun i -> got.[32 * i] = '\001') (List.init (String.length got / 32) Fun.id)

(* Unix.environment, which the runtime does not have *)
let environment =
  let all = lazy (
    call Environ_sizes_get [ out (); out () + 8 ];
    let count = result_int () and size = Int32.to_int (String.get_int32_le (get (out () + 8) 4) 0) in
    let at = alloc ((4 * count) + size) in
    call Environ_get [ at; at + (4 * count) ];
    Array.of_list (List.filteri (fun i _ -> i < count) (String.split_on_char '\000' (get (at + (4 * count)) size))))
  in
  fun () -> try Lazy.force all with Errno _ -> [||]
