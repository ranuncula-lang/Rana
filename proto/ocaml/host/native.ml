(* The native programs: native/main.ml, bin/main.ml, and those with other wasm engines in experiments/extern. *)
open Rana

let main () =
  Host.set ();
  (* a write to a closed pipe fails instead of ending the program. A handler, unlike Signal_ignore, is not passed on to
     the programs that Io.run starts *)
  Sys.set_signal Sys.sigpipe (Signal_handle ignore);
  Platform.wait_input :=
    (fun s ->
      match Unix.select [ Unix.stdin ] [] [] s with
      | r, _, _ -> r <> []
      | exception Unix.Unix_error (EINTR, _, _) -> true
      | exception _ -> false);
  Platform.environment := Unix.environment;
  Platform.sleep_ms := (fun ms -> Unix.sleepf (ms /. 1000.));
  Platform.real_path :=
    (fun p -> try Unix.realpath p with Unix.Unix_error (e, _, _) -> raise (Sys_error (p ^ ": " ^ Unix.error_message e)));
  Platform.random_bytes :=
    (fun n -> In_channel.with_open_bin "/dev/urandom" (fun c -> Option.get (In_channel.really_input_string c n)));
  Platform.run_program := Process.run;
  Platform.http_send := Http_client.send;
  Cli.serve := Serve.main;
  Cli.bundle := Bundle_files.main;
  Cli.main ()
