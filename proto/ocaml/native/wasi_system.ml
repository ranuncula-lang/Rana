(* the files and clocks of Rana_host.Wasi in the native program: calls of the system *)
open Rana_host.Wasi

external openat : int -> string -> int -> int -> int -> int = "rana_wasi_open"
external stat : int -> string -> string = "rana_wasi_stat"
external readlink : int -> string -> string = "rana_wasi_readlink"
external mkdir : int -> string -> unit = "rana_wasi_mkdir"
external unlink : int -> string -> bool -> unit = "rana_wasi_unlink"
external rename : int -> string -> int -> string -> unit = "rana_wasi_rename"
external link : int -> string -> int -> string -> unit = "rana_wasi_link"
external symlink : string -> int -> string -> unit = "rana_wasi_symlink"
external utimes : int -> string -> int64 -> int64 -> unit = "rana_wasi_utimes"
external entries : int -> (string * int64 * int) list = "rana_wasi_entries"
external clock : int -> bool -> int64 = "rana_wasi_clock"
external buffered : in_channel -> int = "rana_wasi_buffered"
external descr : int -> Unix.file_descr = "%identity"

let number : Unix.error -> int = function
  | E2BIG -> 1 | EACCES -> acces | EAGAIN | EWOULDBLOCK -> 6 | EBADF -> badf | EBUSY -> 10 | EEXIST -> exist | EFBIG -> 22
  | EINTR -> 27 | EINVAL -> inval | EISDIR -> isdir | ELOOP -> loop | EMFILE -> 33 | EMLINK -> mlink | ENAMETOOLONG -> nametoolong
  | ENFILE -> 41 | ENODEV -> 43 | ENOENT -> noent | ENOMEM -> 48 | ENOSPC -> 51 | ENOTDIR -> notdir | ENOTEMPTY -> 55
  | ENOTTY -> 59 | ENXIO -> 60 | EOVERFLOW -> 61 | EPERM -> perm | EPIPE -> 64 | EROFS -> 69 | ESPIPE -> spipe | EXDEV -> 75
  | EOPNOTSUPP -> notsup
  | _ -> io
let sys f = try f () with Unix.Unix_error (e, _, _) -> fail (number e)

let open_ fd name ~oflags ~fdflags ~access = sys (fun () -> openat fd name oflags fdflags access)
let here () = open_ (-1) "." ~oflags:2 ~fdflags:0 ~access:read_only
let close fd = sys (fun () -> Unix.close (descr fd))
let stat fd name = sys (fun () -> stat fd name)
let readlink fd name = sys (fun () -> readlink fd name)
let mkdir fd name = sys (fun () -> mkdir fd name)
let unlink fd name ~folder = sys (fun () -> unlink fd name folder)
let rename a b c d = sys (fun () -> rename a b c d)
let link a b c d = sys (fun () -> link a b c d)
let symlink target fd name = sys (fun () -> symlink target fd name)
let utimes fd name a m = sys (fun () -> utimes fd name a m)
let entries fd = sys (fun () -> entries fd)
let read fd b n = sys (fun () -> Unix.read (descr fd) b 0 n)
let write fd s = sys (fun () -> ignore (Unix.write_substring (descr fd) s 0 (String.length s)))
let seek fd n how = sys (fun () -> Unix.LargeFile.lseek (descr fd) n (match how with 0 -> SEEK_SET | 1 -> SEEK_CUR | _ -> SEEK_END))
let truncate fd n = sys (fun () -> Unix.LargeFile.ftruncate (descr fd) n)
let sync fd = sys (fun () -> Unix.fsync (descr fd))
let clock id resolution = sys (fun () -> clock id resolution)
let wait ~input ns =
  let s = Int64.to_float ns *. 1e-9 in
  if input then match Unix.select [ Unix.stdin ] [] [] s with r, _, _ -> r <> [] | exception Unix.Unix_error (EINTR, _, _) -> false
  else begin Unix.sleepf s; false end
