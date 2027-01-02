(* WASI 0.1 for `extern` in the native program and the WASI program: files, clocks, random bytes and poll_oneoff;
   Wasm_host.wasi_call has the arguments, the environment and the exit code. What differs between the two programs is
   System: the calls of the system, or those of the WASI host.

   A module sees the current folder as "." (descriptor 3) and nothing outside it. A path is walked one name at a time
   from an open folder to the next, without following a link. So a folder that another process replaces by a link in the
   meantime does not lead outside, as it could if the path were checked first and used after that. What a link holds is
   walked in the same way: it may be relative and stay inside. The root of a path is the folder of its descriptor, as in
   wasmtime, so `..` does not lead out of a folder that the module opened either. *)
open Rana

(* ---- errors: the numbers of WASI ---- *)
exception Errno of int

let acces, badf, exist, ilseq, inval, io, isdir, loop, mlink, nametoolong, noent, nosys, notdir, notsock, notsup, perm, spipe, notcapable =
  (2, 8, 20, 25, 28, 29, 31, 32, 34, 37, 44, 52, 54, 57, 58, 63, 70, 76)
let fail e = raise (Errno e)

(* ---- rights, as those that the Scala version reports ---- *)
let can_read = 1 lsl 1
let can_write = 1 lsl 6
let bits = List.fold_left (fun r n -> r lor (1 lsl n)) 0
let file_rights = bits [ 0; 1; 2; 3; 4; 5; 6; 7; 8; 21; 22; 23; 27 ]
(* of file_rights, those that reading needs, and those that writing needs *)
let file_reads = bits [ 1; 2; 5; 7; 21; 23; 27 ]
let file_writes = bits [ 0; 2; 4; 5; 6; 8; 21; 22; 23; 27 ]
let folder_rights = bits [ 0; 3; 4; 9; 10; 11; 12; 13; 14; 15; 16; 17; 18; 19; 20; 21; 23; 24; 25; 26 ]

(* the access that open_ asks for *)
let only_walk, read_only, write_only, read_write = (0, 1, 2, 3)

(* None of these follows a symbolic link. A name is one name in an open folder; "" is the descriptor itself. They raise
   Errno. Numbers of 64 bits are int64: an int of the WASI program has 31 *)
module type System = sig
  val here : unit -> int (* the current folder, open *)
  val open_ : int -> string -> oflags:int -> fdflags:int -> access:int -> int (* oflags and fdflags as in path_open *)
  val close : int -> unit
  val stat : int -> string -> string (* the bytes of a filestat *)
  val readlink : int -> string -> string
  val mkdir : int -> string -> unit
  val unlink : int -> string -> folder:bool -> unit
  val rename : int -> string -> int -> string -> unit
  val link : int -> string -> int -> string -> unit
  val symlink : string -> int -> string -> unit
  val utimes : int -> string -> int64 -> int64 -> unit (* in nanoseconds; -1: now, -2: as it is *)
  val entries : int -> (string * int64 * int) list
  val read : int -> bytes -> int -> int
  val write : int -> string -> unit (* all of it *)
  val seek : int -> int64 -> int -> int64 (* from 0: the start, 1: here, 2: the end *)
  val truncate : int -> int64 -> unit
  val sync : int -> unit
  val clock : int -> bool -> int64 (* of 0: realtime or 1: monotonic; true: its resolution *)
  val buffered : in_channel -> int (* the bytes that were read from the system and not taken yet *)
  val wait : input:bool -> int64 -> bool (* for some nanoseconds (-1: for ever), or for standard input: whether it has some *)
end

module Make (S : System) = struct
let open_ fd name ?(oflags = 0) ?(fdflags = 0) access = S.open_ fd name ~oflags ~fdflags ~access
let close fd = try S.close fd with Errno _ -> ()

(* ---- descriptors ---- *)
type folder = { fd : int; preopened : string option; mutable listed : (string * int64 * int) array (* by fd_readdir *) }
type descriptor =
  | Input
  | Output of (string -> unit)
  | Folder of folder
  | File of { fd : int; rights : int; flags : int }

type t = (int, descriptor) Hashtbl.t

let release = function Folder { fd; _ } | File { fd; _ } -> close fd | Input | Output _ -> ()

let create (w : Wasm_host.wasi) : t =
  let t = Hashtbl.create 8 in
  Hashtbl.replace t 0 Input;
  Hashtbl.replace t 1 (Output w.out);
  Hashtbl.replace t 2 (Output w.err);
  (match S.here () with
  | fd -> Hashtbl.replace t 3 (Folder { fd; preopened = Some "."; listed = [||] })
  | exception Errno _ -> ());
  Gc.finalise (Hashtbl.iter (fun _ d -> release d)) t;
  t

let add (t : t) d =
  let rec free n = if Hashtbl.mem t n then free (n + 1) else n in
  let n = free 0 in
  Hashtbl.replace t n d;
  n

let get (t : t) n = match Hashtbl.find_opt t n with Some d -> d | None -> fail badf
let folder t n = match get t n with Folder { fd; _ } -> fd | _ -> fail notdir

(* ---- paths ---- *)

(* whether the last name of a path had a `/` after it: it must be a folder then *)
type place = { dir : int; name : string; slash : bool }

(* f with the folder that holds the last name of path, and that name ("." for the folder itself). With follow, the name
   is not a link *)
let walk root path ~follow f =
  if path = "" then fail noent;
  if String.contains path '\000' then fail inval;
  if Cp.check_utf8 path <> Ok () then fail ilseq;
  if path.[0] = '/' then fail perm;
  (* the folders from root to the current one, the last one first; root is not closed *)
  let stack = ref [] and links = ref 0 in
  let current () = match !stack with fd :: _ -> fd | [] -> root in
  let parts p = String.split_on_char '/' p in
  let expand target rest =
    incr links;
    if !links > 40 then fail loop;
    if target = "" then fail noent;
    if target.[0] = '/' then fail perm;
    parts target @ rest
  in
  let link_at name = match S.readlink (current ()) name with l -> Some l | exception Errno e when e = inval || e = noent -> None in
  let blank = List.for_all (fun p -> p = "" || p = ".") in
  let rec go = function
    | [] -> f { dir = current (); name = "."; slash = true }
    | ("" | ".") :: rest -> go rest
    | ".." :: rest -> (
      match !stack with
      | [] -> fail perm
      | fd :: below -> close fd; stack := below; go rest)
    | name :: rest when blank rest -> (
      (* a name followed by `/` or `/.` is a folder *)
      let slash = rest <> [] in
      match if follow then link_at name else None with
      | Some target -> go (expand target rest)
      | None -> f { dir = current (); name; slash })
    | name :: rest -> (
      match open_ (current ()) name ~oflags:2 only_walk with
      | fd -> stack := fd :: !stack; go rest
      | exception Errno e when e = loop || e = notdir || e = mlink -> (
        match link_at name with Some target -> go (expand target rest) | None -> fail e))
  in
  Fun.protect ~finally:(fun () -> List.iter close !stack) (fun () -> go (parts path))

let kind stat = Char.code stat.[16]
let size fd = String.get_int64_le (S.stat fd "") 32
let is_folder p = kind (S.stat p.dir p.name) = 3
let folder_if_slash p = if p.slash && not (is_folder p) then fail notdir

(* ---- poll_oneoff: waiting for a time and for standard input; files and output are always ready ---- *)
let poll t (a : int array) ~(read : int -> int -> string) ~(write : int -> string -> unit) =
  let count = a.(2) in
  if count = 0 then fail inval;
  let event user kind ?(error = 0) ?(bytes = 0L) () =
    let b = Bytes.make 32 '\000' in
    Bytes.blit_string user 0 b 0 8;
    Bytes.set_uint16_le b 8 error;
    Bytes.set_uint8 b 10 kind;
    Bytes.set_int64_le b 16 bytes;
    Bytes.to_string b
  in
  let ready = ref [] and clocks = ref [] and inputs = ref [] in
  let subscriptions = List.init count (fun i -> read (a.(0) + (48 * i)) 48) in
  List.iter
    (fun s ->
      let user = String.sub s 0 8 and kind = Char.code s.[8] in
      let now e = ready := e :: !ready in
      match kind with
      | 0 ->
        let id = Int32.to_int (String.get_int32_le s 16) in
        if id <> 0 && id <> 1 then fail inval;
        let n = String.get_int64_le s 24 in
        (* unsigned; over 2^62 ns is for ever *)
        let n = if Int64.compare n 0L < 0 then Int64.max_int else n in
        let absolute = String.get_uint16_le s 40 land 1 = 1 in
        let left = if absolute then Int64.sub n (S.clock id false) else n in
        (* when it is over, by the monotonic clock *)
        clocks := (Int64.add (min (Int64.div Int64.max_int 2L) left) (S.clock 1 false), event user 0 ()) :: !clocks
      | 1 | 2 -> (
        let fd = Int32.to_int (String.get_int32_le s 16) in
        match Hashtbl.find_opt t fd with
        | None -> now (event user kind ~error:badf ())
        | Some Input when kind = 1 -> inputs := (fun bytes -> event user 1 ~bytes ()) :: !inputs
        | Some (Output _) when kind = 2 -> now (event user 2 ())
        | Some (File f) ->
          let bytes = if kind = 2 then 0L else try max 0L (Int64.sub (size f.fd) (S.seek f.fd 0L 1)) with Errno _ -> 0L in
          now (event user kind ~bytes ())
        | Some _ -> now (event user kind ~error:notsup ()))
      | _ -> fail inval)
    subscriptions;
  let rec wait () =
    let now = S.clock 1 false in
    let events = List.filter_map (fun (at, e) -> if Int64.compare at now <= 0 then Some e else None) (List.rev !clocks) in
    let left =
      if !ready <> [] || events <> [] then 0L
      else match !clocks with
        | [] -> -1L
        | l -> Int64.sub (List.fold_left (fun m (at, _) -> min m at) Int64.max_int l) now
    in
    let have = if !inputs = [] then 0 else S.buffered stdin in
    let some_input = have > 0 || ((!inputs <> [] || left <> 0L) && S.wait ~input:(!inputs <> []) left) in
    (* one byte stands for what the system has: how much is not known before it is read *)
    let bytes = Int64.of_int (max 1 have) in
    let events = List.rev !ready @ (if some_input then List.rev_map (fun e -> e bytes) !inputs else []) @ events in
    if events = [] then wait ()
    else begin
      write a.(1) (String.concat "" events);
      let b = Bytes.create 4 in
      Bytes.set_int32_le b 0 (Int32.of_int (List.length events));
      write a.(3) (Bytes.to_string b);
      0
    end
  in
  wait ()

(* a: the arguments, of which wide gives those of 64 bits *)
let call (t : t) (w : Wasm_host.wasi) name (a : int array) ~(wide : int -> int64) ~(read : int -> int -> string) ~(write : int -> string -> unit) =
  (* a length of 2^30 or more is negative in the WASI program, whose int is too short: no memory there is that large *)
  let u32 n =
    let n = if Sys.int_size > 32 then n land ((1 lsl 32) - 1) else n in
    if n < 0 then invalid_arg "memory" else n
  in
  let w32 p v = let b = Bytes.create 4 in Bytes.set_int32_le b 0 (Int32.of_int v); write p (Bytes.to_string b) in
  let w64 p v = let b = Bytes.create 8 in Bytes.set_int64_le b 0 v; write p (Bytes.to_string b) in
  let r32 s i = u32 (Int32.to_int (String.get_int32_le s i)) in
  let text i = read a.(i) (u32 a.(i + 1)) in
  let has flags bit = flags land bit <> 0 in
  (* the pieces of memory of iovs, for a.(1) and a.(2) *)
  let pieces () = List.init (u32 a.(2)) (fun i -> let s = read (a.(1) + (8 * i)) 8 in (r32 s 0, r32 s 4)) in
  (* the most that is taken into memory at once *)
  let step = 65536 in
  let fill take =
    let rec piece p n got =
      if n = 0 then (got, true)
      else
        let want = min n step in
        let b = Bytes.create want in
        let k = take b want in
        write p (Bytes.sub_string b 0 k);
        if k < want then (got + k, false) else piece (p + k) (n - k) (got + k)
    in
    let rec go got = function
      | [] -> got
      | (p, n) :: rest -> ( match piece p n 0 with k, true -> go (got + k) rest | k, false -> got + k)
    in
    go 0 (pieces ())
  in
  let drain put =
    let rec piece p n = if n > 0 then begin let k = min n step in put (read p k); piece (p + k) (n - k) end in
    List.fold_left (fun sum (p, n) -> piece p n; sum + n) 0 (pieces ())
  in
  let negative n = Int64.compare n 0L < 0 in
  (* with the position of fd at n, and then where it was *)
  let at_position fd n f =
    if negative n then fail inval;
    let old = S.seek fd 0L 1 in
    ignore (S.seek fd n 0);
    Fun.protect ~finally:(fun () -> ignore (S.seek fd old 0)) f
  in
  (* the descriptor of a file; of a stream that is the error given *)
  let file ?(stream = inval) n = match get t n with File f -> f.fd | Folder _ -> fail isdir | Input | Output _ -> fail stream in
  let time value set now = match (has a.(Array.length a - 1) set, has a.(Array.length a - 1) now) with
    | true, true -> fail inval
    | true, false -> if negative value then fail inval; value
    | false, true -> -1L
    | false, false -> -2L
  in
  let follow flags = has flags 1 in
  let clock_id n = match n with 0 | 1 -> n | 2 | 3 -> fail notsup | _ -> fail inval in
  let ok () = 0 in
  let run () =
    match name with
    | "clock_res_get" -> w64 a.(1) (S.clock (clock_id a.(0)) true); 0
    | "clock_time_get" -> w64 a.(2) (S.clock (clock_id a.(0)) false); 0
    | "sched_yield" -> 0
    | "poll_oneoff" -> poll t (Array.mapi (fun i n -> if i = 2 then u32 n else n) a) ~read ~write
    | "fd_advise" -> if negative (wide 1) || negative (wide 2) then fail inval; ignore (file ~stream:spipe a.(0)); 0
    | "fd_allocate" ->
      if negative (wide 1) || Int64.compare (wide 2) 0L <= 0 then fail inval;
      let fd = file a.(0) in
      let wanted = Int64.add (wide 1) (wide 2) in
      if negative wanted then fail 22;
      if Int64.compare (size fd) wanted < 0 then S.truncate fd wanted;
      0
    | "fd_close" ->
      let d = get t a.(0) in
      Hashtbl.remove t a.(0);
      release d;
      0
    | "fd_datasync" | "fd_sync" -> (
      match get t a.(0) with
      | File { fd; _ } -> S.sync fd; 0
      | _ -> fail inval)
    | "fd_fdstat_get" ->
      let kind, flags, rights, inheriting =
        match get t a.(0) with
        | Input -> (2, 0, can_read, 0)
        | Output _ -> (2, 0, can_write, 0)
        | Folder _ -> (3, 0, folder_rights, folder_rights lor file_rights)
        | File f -> (kind (S.stat f.fd ""), f.flags, f.rights land file_rights, 0)
      in
      let b = Bytes.make 24 '\000' in
      Bytes.set_uint8 b 0 kind;
      Bytes.set_uint16_le b 2 flags;
      Bytes.set_int64_le b 8 (Int64.of_int rights);
      Bytes.set_int64_le b 16 (Int64.of_int inheriting);
      write a.(1) (Bytes.to_string b);
      0
    | "fd_fdstat_set_flags" -> (
      match get t a.(0) with
      | Folder _ -> 0
      | File f -> if f.flags = a.(1) then 0 else fail notsup
      | Input | Output _ -> fail inval)
    | "fd_fdstat_set_rights" -> fail notsup
    | "fd_filestat_get" ->
      write a.(1)
        (match get t a.(0) with
        | Folder { fd; _ } | File { fd; _ } -> S.stat fd ""
        | Input | Output _ -> String.init 64 (function 16 -> '\002' | 24 -> '\001' | _ -> '\000'));
      0
    | "fd_filestat_set_size" -> if negative (wide 1) then fail inval; S.truncate (file a.(0)) (wide 1); 0
    | "fd_filestat_set_times" -> (
      match get t a.(0) with
      | Folder { fd; _ } | File { fd; _ } -> S.utimes fd "" (time (wide 1) 1 2) (time (wide 2) 4 8); 0
      | Input | Output _ -> fail inval)
    | "fd_prestat_get" -> (
      match get t a.(0) with
      | Folder { preopened = Some n; _ } -> w32 a.(1) 0; w32 (a.(1) + 4) (String.length n); 0
      | _ -> fail badf)
    | "fd_prestat_dir_name" -> (
      match get t a.(0) with
      | Folder { preopened = Some n; _ } -> if u32 a.(2) < String.length n then fail nametoolong; write a.(1) n; 0
      | _ -> fail badf)
    | "fd_read" ->
      let got =
        match get t a.(0) with
        | Input ->
          (* one read: a second one could wait for input that does not come *)
          (match List.find_opt (fun (_, n) -> n > 0) (pieces ()) with
          | None -> 0
          | Some (p, n) ->
            let b = Bytes.create (min n step) in
            let k = input stdin b 0 (Bytes.length b) in
            write p (Bytes.sub_string b 0 k);
            k)
        | Output _ -> fail badf
        | Folder _ -> fail isdir
        | File f -> if not (has f.rights can_read) then fail notcapable; fill (S.read f.fd)
      in
      w32 a.(3) got;
      0
    | "fd_pread" -> (
      match get t a.(0) with
      | File f ->
        if not (has f.rights can_read) then fail notcapable;
        w32 a.(4) (at_position f.fd (wide 3) (fun () -> fill (S.read f.fd)));
        0
      | Input -> fail spipe
      | Output _ -> fail badf
      | Folder _ -> fail isdir)
    | "fd_write" ->
      let put =
        match get t a.(0) with
        | Output out -> out
        | Input -> fail badf
        | Folder _ -> fail isdir
        | File f -> if not (has f.rights can_write) then fail notcapable; S.write f.fd
      in
      w32 a.(3) (drain put);
      0
    | "fd_pwrite" -> (
      match get t a.(0) with
      | File f ->
        if not (has f.rights can_write) then fail notcapable;
        if has f.flags 1 then fail notsup;
        w32 a.(4) (at_position f.fd (wide 3) (fun () -> drain (S.write f.fd)));
        0
      | Output _ -> fail spipe
      | Input -> fail badf
      | Folder _ -> fail isdir)
    | "fd_readdir" -> (
      match get t a.(0) with
      | Folder d ->
        let from = wide 3 in
        if negative from then fail inval;
        (* listed once for all calls: the module may remove entries between them *)
        if from = 0L then d.listed <- Array.of_list (S.entries d.fd);
        let room = u32 a.(2) in
        let b = Buffer.create 4096 in
        let i = ref (Int64.to_int (min from (Int64.of_int (Array.length d.listed)))) in
        while !i < Array.length d.listed && Buffer.length b < room do
          let name, inode, kind = d.listed.(!i) in
          incr i;
          Buffer.add_int64_le b (Int64.of_int !i);
          Buffer.add_int64_le b inode;
          Buffer.add_int32_le b (Int32.of_int (String.length name));
          Buffer.add_int32_le b (Int32.of_int kind);
          Buffer.add_string b name
        done;
        let n = min room (Buffer.length b) in
        write a.(1) (Buffer.sub b 0 n);
        w32 a.(4) n;
        0
      | _ -> fail notdir)
    | "fd_renumber" ->
      let d = get t a.(0) in
      let old = get t a.(1) in
      if a.(0) <> a.(1) then begin
        release old;
        Hashtbl.remove t a.(0);
        Hashtbl.replace t a.(1) d
      end;
      0
    | "fd_seek" ->
      if a.(2) < 0 || a.(2) > 2 then fail inval;
      w64 a.(3) (S.seek (file ~stream:spipe a.(0)) (wide 1) a.(2));
      0
    | "fd_tell" -> w64 a.(1) (S.seek (file ~stream:spipe a.(0)) 0L 1); 0
    | "path_create_directory" -> ok (walk (folder t a.(0)) (text 1) ~follow:false (fun p -> if p.name = "." then fail exist; S.mkdir p.dir p.name))
    | "path_filestat_get" ->
      let path = text 2 in
      walk (folder t a.(0)) path ~follow:(follow a.(1) || path <> "" && path.[String.length path - 1] = '/') (fun p ->
          folder_if_slash p;
          write a.(4) (S.stat p.dir p.name));
      0
    | "path_filestat_set_times" ->
      let atime = time (wide 4) 1 2 and mtime = time (wide 5) 4 8 in
      walk (folder t a.(0)) (text 2) ~follow:(follow a.(1)) (fun p -> folder_if_slash p; S.utimes p.dir p.name atime mtime);
      0
    | "path_link" ->
      let from = folder t a.(0) and into = folder t a.(4) in
      walk from (text 2) ~follow:(follow a.(1)) (fun p ->
          folder_if_slash p;
          if is_folder p then fail acces;
          walk into (text 5) ~follow:false (fun q -> if q.name = "." then fail exist; if q.slash then fail noent; S.link p.dir p.name q.dir q.name));
      0
    | "path_open" ->
      let root = folder t a.(0) and oflags = a.(4) and rights = a.(5) and fdflags = a.(7) in
      let creates = has oflags 1 and as_folder = has oflags 2 in
      if creates && as_folder then fail inval;
      let path = text 2 in
      let fd =
        walk root path ~follow:(follow a.(1) && not (has oflags 4)) (fun p ->
            let reads = has rights can_read and writes = has rights can_write || has oflags 8 in
            (* only an entry that is not there, or a file, is created *)
            if p.slash && creates then fail (if is_folder p then isdir else notdir);
            open_ p.dir p.name
              ~oflags:((if p.slash then 2 else 0) lor (oflags land 15))
              ~fdflags
              (if writes then if reads then read_write else write_only else read_only))
      in
      let d = if kind (S.stat fd "") = 3 then Folder { fd; preopened = None; listed = [||] } else File { fd; rights; flags = fdflags } in
      let n = add t d in
      w32 a.(8) n;
      0
    | "path_readlink" ->
      let target = walk (folder t a.(0)) (text 1) ~follow:false (fun p -> S.readlink p.dir p.name) in
      (* where the folder is, is not shown *)
      if target <> "" && target.[0] = '/' then fail perm;
      let n = min (String.length target) (u32 a.(4)) in
      write a.(3) (String.sub target 0 n);
      w32 a.(5) n;
      0
    | "path_remove_directory" -> ok (walk (folder t a.(0)) (text 1) ~follow:false (fun p -> S.unlink p.dir p.name ~folder:true))
    | "path_rename" ->
      let from = folder t a.(0) and into = folder t a.(3) in
      walk from (text 1) ~follow:false (fun p ->
          folder_if_slash p;
          let moves_folder = is_folder p in
          walk into (text 4) ~follow:false (fun q -> if q.slash && not moves_folder then fail notdir; S.rename p.dir p.name q.dir q.name));
      0
    | "path_symlink" ->
      let target = text 0 in
      if target = "" then fail noent;
      if target.[0] = '/' then fail perm;
      if String.contains target '\000' then fail inval;
      walk (folder t a.(2)) (text 3) ~follow:false (fun p -> if p.name = "." || p.slash then fail exist; S.symlink target p.dir p.name);
      0
    | "path_unlink_file" ->
      walk (folder t a.(0)) (text 1) ~follow:false (fun p ->
          if is_folder p then fail isdir;
          if p.slash then fail notdir;
          S.unlink p.dir p.name ~folder:false);
      0
    | "sock_shutdown" -> ignore (get t a.(0)); fail notsock
    | "sock_accept" | "sock_recv" | "sock_send" | "proc_raise" -> fail nosys
    | _ -> Wasm_host.wasi_call w name a ~read ~write
  in
  try Wasm_host.in_memory run with Errno e -> e
end
