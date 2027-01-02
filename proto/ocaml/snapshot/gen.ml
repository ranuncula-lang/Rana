(* Writes the state of the checker after the prelude, in the format of Marshal, as an OCaml module that makes the driver
   start from it. The WASM versions need one written by WASM: ints have 31 bits there, and the digits of big integers 15. *)
open Rana

let () =
  let ds, c = Driver.check_prelude () in
  let data = Marshal.to_string (ds, c, !Types.counter) [] in
  print_string "let data = \"";
  String.iteri (fun i ch -> if i mod 40 = 0 then print_string "\\\n   "; Printf.printf "\\x%02x" (Char.code ch)) data;
  print_string
    {|"

let () =
  Rana.Driver.restore_prelude :=
    Some
      (fun () ->
        let ds, c, counter = (Marshal.from_string data 0 : Rana.Desugar.t * Rana.Base.t * int) in
        Rana.Types.counter := counter;
        (ds, c))
|}
