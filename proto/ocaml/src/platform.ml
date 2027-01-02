(* The operating system as the built-ins see it. Only the standard library is used here; what needs more (processes,
   symbolic links, the clock) is a hook that the native and WASM programs set. *)
type sys_err = Not_found_ | Denied | Other of string

exception Sys_err of sys_err

let fail s = raise (Sys_err (Other s))
let lstat_link : (string -> bool) ref = ref (fun _ -> false)
let real_path : (string -> string) ref = ref (fun p -> p)
let now_ms : (unit -> float) ref = ref (fun () -> 0.)
let monotonic_ns : (unit -> int64) ref = ref (fun () -> 0L)
let sleep_ms : (float -> unit) ref = ref ignore
let utc_offset_minutes : (unit -> int) ref = ref (fun () -> 0)
let run_program : (string -> string list -> string -> int * string * string) ref =
  ref (fun p _ _ -> fail (p ^ ": programs cannot be started here"))
(* the method, the URL, the headers and the body; the status, the headers and the body of the response, or the text of
   NetworkError *)
let http_send : (string -> string -> (string * string) list -> string -> (int * (string * string) list * string, string) result) ref =
  ref (fun _ url _ _ -> Error (url ^ ": this version of rana has no access to the network"))
let random_bytes : (int -> string) ref =
  ref (fun n ->
      (* the seed comes from the system: random_get of WASI, crypto of JavaScript *)
      let st = Random.State.make_self_init () in
      String.init n (fun _ -> Char.chr (Random.State.int st 256)))

(* the name of a host without files and processes, for the message of what needs them *)
let bare : string option ref = ref None

let exists p = !bare = None && Sys.file_exists p
let is_dir p = !bare = None && (try Sys.is_directory p with Sys_error _ -> false)
let is_file p = !bare = None && (try Sys.is_regular_file p with Sys_error _ -> false)
let current_dir () = if !bare = None then Sys.getcwd () else "/"
let valid s = Cp.check_utf8 s = Ok ()

(* the reason in a Sys_error, whose text is "PATH: REASON" *)
let of_sys_error path msg =
  let ends s = String.ends_with ~suffix:s msg in
  (* the messages of Node.js: "Error: ENOENT: no such file or directory, open 'PATH'" *)
  let node code = String.starts_with ~prefix:("Error: " ^ code ^ ":") msg in
  if ends "No such file or directory" || ends "Not a directory" || node "ENOENT" || node "ENOTDIR" then Not_found_
  else if ends "Permission denied" || node "EACCES" then Denied
  else Other (if String.starts_with ~prefix:path msg then msg else path ^ ": " ^ msg)

let attempt path f =
  match Option.iter (fun host -> fail (path ^ ": not available in " ^ host)) !bare; f () with
  | x -> Ok x
  | exception Sys_error m -> Error (of_sys_error path m)
  | exception Sys_err e -> Error e

let read_bytes path =
  if is_dir path then raise (Sys_error (path ^ ": Is a directory"));
  In_channel.with_open_bin path In_channel.input_all

(* the files of `extern` that a host without files was given, by path *)
let provided : (string, string) Hashtbl.t = Hashtbl.create 1

let read_module path =
  match Hashtbl.find_opt provided path with
  | Some b -> b
  | None -> if is_file path then read_bytes path else raise (Sys_error path)

let read_file path = attempt path (fun () -> read_bytes path)

let write_file path b =
  attempt path (fun () -> Out_channel.with_open_bin path (fun c -> Out_channel.output_string c b))

let names_in path =
  if exists path && not (is_dir path) then Error (Other (path ^ ": not a folder"))
  else attempt path (fun () -> Array.to_list (Sys.readdir path))

let list_dir path =
  match names_in path with
  | Ok ns when List.for_all valid ns -> Ok (List.sort String.compare ns)
  | Ok _ -> Error (Other (path ^ ": contains a name that is not valid UTF-8"))
  | Error e -> Error e

let glob_names path = match names_in path with Ok ns -> Some (List.filter valid ns) | Error _ -> None

let remove_file path =
  if is_dir path then Error (Other (path ^ ": is a folder (io.remove-file only removes files)"))
  else attempt path (fun () -> Sys.remove path)

let make_dir path =
  if is_dir path then Ok ()
  else if exists path then Error (Other (path ^ ": a file with the same name exists"))
  else attempt path (fun () -> Sys.mkdir path 0o777)

let real_path_of path =
  attempt path (fun () ->
      if not (exists path) then raise (Sys_err Not_found_);
      let r = !real_path path in
      if valid r then r else fail (path ^ ": contains a name that is not valid UTF-8"))

(* whether standard input has something to read, or ends, within a number of seconds *)
let wait_input : (float -> bool) ref = ref (fun _ -> false)
let environment : (unit -> string array) ref = ref (fun () -> [||])
let getenv n = match if !bare = None then Sys.getenv_opt n else None with Some v when valid v -> Some v | _ -> None
let dir_of path = Filename.dirname path
let join dir rel = if Filename.is_relative rel then Filename.concat dir rel else rel

(* the files with an extension directly in a folder, except those starting with `_`, sorted by name *)
let files_ending dir ext =
  match names_in dir with
  | Error _ -> []
  | Ok ns ->
    List.filter (fun n -> String.ends_with ~suffix:ext n && n.[0] <> '_' && is_file (join dir n)) ns
    |> List.sort String.compare
    |> List.map (join dir)

let source_files dir = files_ending dir ".rana"
let old_source_files dir = files_ending dir ".rncl"
