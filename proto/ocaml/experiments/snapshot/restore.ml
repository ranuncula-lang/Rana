open Rana

let set data =
  Driver.restore_prelude :=
    Some
      (fun () ->
        let (ds, c, counter) : Desugar.t * Base.t * int = Marshal.from_string data 0 in
        Types.counter := counter;
        (ds, c))
