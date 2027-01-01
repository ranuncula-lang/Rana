(* What both programs take from the Unix library. *)
open Rana

let set () =
  Platform.wait_input :=
    (fun s ->
      match Unix.select [ Unix.stdin ] [] [] s with
      | r, _, _ -> r <> []
      | exception Unix.Unix_error (EINTR, _, _) -> true
      | exception _ -> false);
  Platform.now_ms := (fun () -> Unix.gettimeofday () *. 1000.);
  Platform.monotonic_ns := (fun () -> Int64.of_float (Unix.gettimeofday () *. 1e9));
  Platform.lstat_link := (fun p -> try (Unix.lstat p).st_kind = S_LNK with Unix.Unix_error _ -> false);
  Platform.utc_offset_minutes :=
    (fun () ->
      let t = Unix.time () in
      let utc, _ = Unix.mktime { (Unix.gmtime t) with tm_isdst = (Unix.localtime t).tm_isdst } in
      int_of_float (Float.floor ((t -. utc) /. 60.)))
