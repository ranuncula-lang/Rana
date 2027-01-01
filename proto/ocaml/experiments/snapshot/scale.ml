(* how the time of Marshal grows with the number of blocks *)
let () =
  List.iter
    (fun n ->
      let l = List.init n (fun i -> (i, string_of_int i)) in
      let t0 = Unix.gettimeofday () in
      let s = Marshal.to_string l [] in
      let t1 = Unix.gettimeofday () in
      let k = List.length (Marshal.from_string s 0 : (int * string) list) in
      let t2 = Unix.gettimeofday () in
      let s' = Marshal.to_string l [ No_sharing ] in
      let t3 = Unix.gettimeofday () in
      if k <> n then failwith "read";
      Printf.printf "%7d blocks: write %8.2f ms, read %6.2f ms, write without sharing %6.2f ms (%d bytes)\n%!" (3 * n)
        ((t1 -. t0) *. 1e3) ((t2 -. t1) *. 1e3) ((t3 -. t2) *. 1e3) (String.length s'))
    [ 1000; 4000; 16000; 64000 ]
