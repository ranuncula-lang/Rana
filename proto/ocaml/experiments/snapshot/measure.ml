open Rana
let time name n f =
  let best = ref infinity and r = ref None in
  for _ = 1 to n do let t = Unix.gettimeofday () in r := Some (f ()); best := min !best (Unix.gettimeofday () -. t) done;
  Printf.printf "%-34s %8.2f ms\n%!" name (!best *. 1e3); Option.get !r
let () =
  let (ds, c) = time "check the prelude" 3 Driver.check_prelude in
  Printf.printf "pending %d %d %d %d externs %d codes %d\n" (List.length c.pending) (List.length c.pending_apps) (List.length c.dobinds) (List.length c.coercions) (List.length ds.externs) (Hashtbl.length c.codes);
  let s = time "marshal all" 3 (fun () -> Marshal.to_string (ds, c, !Types.counter) []) in
  Printf.printf "all %d bytes\n" (String.length s);
  ignore (time "unmarshal all" 5 (fun () -> (Marshal.from_string s 0 : Desugar.t * Base.t * int)));
  let code = Hashtbl.fold (fun k v l -> (k, v) :: l) c.codes [] in
  let cs = Marshal.to_string code [] in
  Printf.printf "code %d bytes\n" (String.length cs);
  ignore (time "unmarshal code" 5 (fun () -> (Marshal.from_string cs 0 : (string * Core.t) list)));
  let saved = Hashtbl.copy c.codes in
  Hashtbl.reset c.codes;
  let r = Marshal.to_string (ds, c, !Types.counter) [] in
  Printf.printf "rest %d bytes\n" (String.length r);
  ignore (time "unmarshal rest" 5 (fun () -> (Marshal.from_string r 0 : Desugar.t * Base.t * int)));
  ignore saved
