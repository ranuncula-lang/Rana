(* Reads lines PATTERN \001 TEXT \001 REPLACEMENT (\002 for a line break) and writes what oracle/ writes.
   fuzz rx | fuzz re; fuzz time ENGINE PATTERN TEXT COUNT *)
open Rana

let map a b = String.map (fun c -> if c = a then b else c)
let engine = function "re" -> Rx_re.engine | _ -> Rx.pike

let line make l =
  match String.split_on_char '\001' l with
  | [ pat; text; rep ] -> (
    let text = map '\002' '\n' text and rep = map '\002' '\n' rep in
    match make (map '\002' '\n' pat) with
    | exception Rx.Error m -> "E " ^ m
    | exception (Failure _ | Rx_re.Too_many_classes) -> "unsupported"
    | (e : Rx.engine) ->
      let b = Buffer.create 100 in
      Rx.iter e text ~want:e.slots (fun m ->
          for g = 0 to (e.slots / 2) - 1 do
            if m.(2 * g) < 0 || m.((2 * g) + 1) < 0 then Buffer.add_string b "_,"
            else Printf.bprintf b "%d-%d," m.(2 * g) m.((2 * g) + 1)
          done;
          Buffer.add_char b ';');
      Printf.sprintf "%b %s %s %s" (e.whole text) (Buffer.contents b) (Rx.replace e rep text)
        (String.concat "\003" (Rx.split e text)))
  | _ -> "?"

let () =
  match Array.to_list Sys.argv with
  | [ _; "time"; e; pat; text; n ] ->
    let text = String.concat "" (List.init (int_of_string n) (fun _ -> text)) in
    let t0 = Sys.time () in
    let e = engine e pat in
    let t1 = Sys.time () in
    let k = List.length (Rx.find_all e text) in
    Printf.printf "%d matches in %d bytes, compile %.2f ms, find-all %.1f ms\n" k (String.length text) ((t1 -. t0) *. 1e3)
      ((Sys.time () -. t1) *. 1e3)
  | _ :: e :: _ ->
    let make = engine e in
    (try while true do print_endline (map '\n' '\002' (line make (input_line stdin))) done with End_of_file -> ())
  | _ -> prerr_endline "usage: fuzz rx | re | time ENGINE PATTERN TEXT COUNT"
