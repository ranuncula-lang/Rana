(* A source text, held as code points. Offsets count code points; columns are 1-based code point counts. *)
type t = { name : string; cps : int array; mutable starts : int array }

let make name text = { name; cps = Cp.array text; starts = [||] }

let line_starts s =
  if Array.length s.starts = 0 then begin
    let l = ref [ 0 ] in
    Array.iteri (fun i c -> if c = 10 then l := (i + 1) :: !l) s.cps;
    s.starts <- Array.of_list (List.rev !l)
  end;
  s.starts

(* line (1-based) and the offset where it starts *)
let line_of s off =
  let st = line_starts s in
  let lo = ref 0 and hi = ref (Array.length st - 1) in
  while !lo < !hi do
    let mid = (!lo + !hi + 1) / 2 in
    if st.(mid) <= off then lo := mid else hi := mid - 1
  done;
  (!lo + 1, st.(!lo))

let line_text s ln =
  let start = (line_starts s).(ln - 1) in
  let stop = ref start in
  while !stop < Array.length s.cps && s.cps.(!stop) <> 10 do incr stop done;
  Cp.slice s.cps start !stop

let slice s a b = Cp.slice s.cps a b

type pos = { src : t; off : int }

let line p = fst (line_of p.src p.off)
let col p = let _, s = line_of p.src p.off in p.off - s + 1
let show_pos p = Printf.sprintf "%s:%d:%d" p.src.name (line p) (col p)
let none = { src = make "<none>" ""; off = 0 }
