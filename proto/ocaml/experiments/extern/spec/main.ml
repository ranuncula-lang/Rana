let () =
  Rana.Wasm_host.engine := Some Rana_spec.Engine.make;
  Rana_host.Native.main ()
