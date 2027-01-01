(* Writes an OCaml file with the state of the checker after the prelude, in the format of Marshal. The WASM version
   needs one written by itself: ints have 31 bits there, and the digits of big integers 15. *)
open Rana

let () =
  let ds, c = Driver.check_prelude () in
  let s = Marshal.to_string (ds, c, !Types.counter) [] in
  print_string "let data = \"";
  String.iteri (fun i ch -> if i mod 40 = 0 then print_string "\\\n   "; Printf.printf "\\x%02x" (Char.code ch)) s;
  print_string "\"\n"
