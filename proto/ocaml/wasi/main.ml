(* The WASI program. A WASI host gives a module no way to run another one, so `extern` uses the reference interpreter of
   WebAssembly, which is part of the program: slow, but it works. What is said of primitives in ../bin/wasm.ml holds
   here too. *)
let () =
  Rana.Wasm_host.engine := Some Rana_spec.Engine.make;
  Rana_host.Host.set ();
  Rana.Cli.main ()
