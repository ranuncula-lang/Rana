(* the reference interpreter inside the WASM version, see bin/wasm.ml *)
let () =
  Rana.Wasm_host.engine := Some Engine.make;
  Rana_host.Host.set ();
  Rana.Cli.main ()
