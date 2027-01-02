(* The WASI program. A WASI host gives a module no way to run another one, so `extern` uses the reference interpreter of
   WebAssembly, which is part of the program: slow, but it works. What is said of primitives in ../bin/wasm.ml holds
   here too. *)
module Files = Rana_host.Wasi.Make (Wasi_system)

(* Rana_host.Wasi keeps an extension in the folder only if the host does not follow a link when it is told so. wasmtime
   does not; node:wasi does, so dist/rana-wasi.js sets this variable (../build-wasm.sh) and an extension gets no files *)
let wasi =
  if Sys.getenv_opt "RANA_WASI_NO_FILES" <> None then None else Some (fun w -> let t = Files.create w in Files.call t w)

let () =
  Rana.Wasm_host.engine := Some (Rana_spec.Engine.make ?wasi);
  Rana_host.Host.set ();
  Rana.Platform.environment := Wasi_system.environment;
  Rana.Cli.main ()
