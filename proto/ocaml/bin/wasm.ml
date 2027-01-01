(* The WASM program. Its primitives must all exist in the WASI runtime of wasm_of_ocaml (a missing one is an import
   that no WASI host has), so Io.run and Io.sleep are not available and Io.real-path only checks that the file is
   there. *)
let () =
  Rana_host.Host.set ();
  Rana.Cli.main ()
