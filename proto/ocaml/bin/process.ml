(* Io.run: start a program, give it input, wait; the exit code, standard output and standard error *)
let run prog args input =
  let fail e = raise (Sys_error (prog ^ ": " ^ Unix.error_message e)) in
  try
    let in_r, in_w = Unix.pipe ~cloexec:true () in
    let out_r, out_w = Unix.pipe ~cloexec:true () in
    let err_r, err_w = Unix.pipe ~cloexec:true () in
    let pid =
      Fun.protect
        ~finally:(fun () -> List.iter Unix.close [ in_r; out_w; err_w ])
        (fun () -> Unix.create_process prog (Array.of_list (prog :: args)) in_r out_w err_w)
    in
    let out = Buffer.create 256 and err = Buffer.create 256 in
    let chunk = Bytes.create 65536 in
    let old = Sys.signal Sys.sigpipe Sys.Signal_ignore in
    let rec go readers sent =
      let writers = if sent < 0 then [] else [ in_w ] in
      if readers <> [] || writers <> [] then begin
        let rs, ws, _ = Unix.select readers writers [] (-1.) in
        let readers =
          List.filter
            (fun fd ->
              if not (List.mem fd rs) then true
              else
                let n = Unix.read fd chunk 0 (Bytes.length chunk) in
                Buffer.add_subbytes (if fd = out_r then out else err) chunk 0 n;
                if n = 0 then Unix.close fd;
                n > 0)
            readers
        in
        let sent =
          if ws = [] then sent
          else
            let left = String.length input - sent in
            let n =
              if left = 0 then 0 else try Unix.write_substring in_w input sent (min left 65536) with Unix.Unix_error _ -> left
            in
            if n = left then begin Unix.close in_w; -1 end else sent + n
        in
        go readers sent
      end
    in
    go [ out_r; err_r ] 0;
    let _, status = Unix.waitpid [] pid in
    Sys.set_signal Sys.sigpipe old;
    ((match status with WEXITED n -> n | WSIGNALED n | WSTOPPED n -> 128 + Sys.signal_to_int n), Buffer.contents out, Buffer.contents err)
  with Unix.Unix_error (e, _, _) -> fail e
