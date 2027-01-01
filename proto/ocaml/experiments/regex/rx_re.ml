(* Rx's patterns matched by ocaml-re. ocaml-re works on bytes and its word boundaries are those of Latin-1, so the
   code points are put into the classes the pattern tells apart, and each class is written as one byte: a word byte
   of ocaml-re for word characters, another for the rest. *)
open Rana

exception Too_many_classes

let word_byte = Array.init 256 (fun i ->
    let c = Char.chr i in
    Re.execp (Re.compile Re.(seq [ bos; alt [ alnum; char '_' ]; eos ])) (String.make 1 c) && i < 128
    || i >= 192 && i <> 215 && i <> 247)

let prepare (ast : Rx.t) =
  let sets = ref [ Lazy.force Rx.perl_w; [ (10, 10) ] ] in
  let rec collect : Rx.t -> unit = function
    | Set s -> if not (List.mem s !sets) then sets := s :: !sets
    | Rep (x, _, _, _) | Cap (_, x) -> collect x
    | Cat l | Alt l -> List.iter collect l
    | Empty | Look _ -> ()
  in
  collect ast;
  let sets = Array.of_list (List.map Array.of_list !sets) in
  let ends = List.sort_uniq compare (0 :: List.concat_map (fun s -> List.concat_map (fun (a, b) -> [ a; b + 1 ]) (Array.to_list s)) (Array.to_list sets)) in
  let classes = Hashtbl.create 32 in
  let words = ref (List.filter (fun i -> word_byte.(i)) (List.init 256 Fun.id)) in
  let others = ref (List.filter (fun i -> (not word_byte.(i)) && i <> 10) (List.init 256 Fun.id)) in
  let take l = match !l with [] -> raise Too_many_classes | x :: r -> l := r; x in
  let w = Array.of_list (Lazy.force Rx.perl_w) in
  let byte c =
    let key = Array.map (fun s -> Rx.in_ranges s c) sets in
    match Hashtbl.find_opt classes key with
    | Some b -> b
    | None ->
      let b = if c = 10 then 10 else take (if Rx.in_ranges w c then words else others) in
      Hashtbl.replace classes key b;
      b
  in
  let starts = Array.of_list ends in
  let bytes = Array.map byte starts in
  let map c =
    let lo = ref 0 and hi = ref (Array.length starts - 1) in
    while !lo < !hi do let m = (!lo + !hi + 1) / 2 in if starts.(m) <= c then lo := m else hi := m - 1 done;
    Char.unsafe_chr bytes.(!lo)
  in
  let ascii = Array.init 128 map in
  let set s =
    let k = ref (-1) in
    Array.iteri (fun i x -> if x = Array.of_list s then k := i) sets;
    Re.alt (Hashtbl.fold (fun key b l -> if key.(!k) then Re.char (Char.chr b) :: l else l) classes [])
  in
  let rec re : Rx.t -> Re.t = function
    | Empty -> Re.epsilon
    | Set [] -> Re.empty
    | Set s -> set s
    | Look (l, _) -> (
      match l with
      | Start -> Re.bos | End -> Re.eos | Line_start -> Re.bol | Line_end -> Re.eol
      | Word -> Re.alt [ Re.bow; Re.eow ] | Not_word -> Re.not_boundary
      | Word_start -> Re.bow | Word_end -> Re.eow
      | Word_start_half | Word_end_half -> failwith "half word boundaries")
    | Rep (x, a, b, greedy) -> (if greedy then Re.greedy else Re.non_greedy) (Re.repn (re x) a b)
    | Cap (_, x) -> Re.group (re x)
    | Cat l -> Re.seq (List.map re l)
    | Alt l -> Re.alt (List.map re l)
  in
  (ascii, map, re ast)

let engine pat : Rx.engine =
  let ast, groups, names = Rx.parse pat in
  let ascii, map, re = prepare ast in
  let c = Re.compile (Re.first re) in
  let whole = lazy (Re.compile (Re.first (Re.whole_string re))) in
  let last = ref "" and mapped = ref "" and offs = ref [||] in
  let prep s =
    if not (s == !last) then begin
      let b = Buffer.create (String.length s) and o = ref [] and i = ref 0 in
      let wide = not (String.for_all (fun c -> c < '\128') s) in
      while !i < String.length s do
        let c = Char.code s.[!i] in
        if wide then o := !i :: !o;
        if c < 128 then begin Buffer.add_char b ascii.(c); incr i end
        else begin
          let d = String.get_utf_8_uchar s !i in
          Buffer.add_char b (map (Uchar.to_int (Uchar.utf_decode_uchar d)));
          i := !i + Uchar.utf_decode_length d
        end
      done;
      last := s;
      mapped := Buffer.contents b;
      offs := if wide then Array.of_list (List.rev (String.length s :: !o)) else [||]
    end
  in
  let out i = if !offs = [||] then i else !offs.(i) in
  let back i =
    if !offs = [||] then i
    else begin
      let lo = ref 0 and hi = ref (Array.length !offs - 1) in
      while !lo < !hi do let m = (!lo + !hi) / 2 in if !offs.(m) < i then lo := m + 1 else hi := m done;
      !lo
    end
  in
  { slots = 2 * (groups + 1); group_names = names;
    whole = (fun s -> prep s; Re.execp (Lazy.force whole) !mapped);
    find =
      (fun s i ~want ->
        prep s;
        match Re.exec_opt ~pos:(back i) c !mapped with
        | None -> None
        | Some g ->
          Some (Array.init want (fun k ->
                    match Re.Group.offset_opt g (k / 2) with
                    | Some (a, b) -> out (if k land 1 = 0 then a else b)
                    | None -> -1))) }
