let () =
  Rana.Wasm_host.engine := Some (Rana_spec.Engine.make ?wasi:None);
  Rana_host.Native.main ()
