(* Bodies of Path.* (reference "Paths"): pure functions on strings; `/` separates parts. *)
let absolute p = p <> "" && p.[0] = '/'
let parts p = List.filter (fun x -> x <> "" && x <> ".") (String.split_on_char '/' p)

let join a b =
  if absolute b || a = "" then b else if a.[String.length a - 1] = '/' then a ^ b else a ^ "/" ^ b

let split p = (if absolute p then [ "/" ] else []) @ parts p
let join_all l = List.fold_left join "" l
let build abs ps = (if abs then "/" else "") ^ String.concat "/" ps
let rec init = function [] | [ _ ] -> [] | x :: r -> x :: init r
let last l = List.nth l (List.length l - 1)

let parent p =
  match parts p with
  | [] -> None
  | [ _ ] -> if absolute p then Some "/" else None
  | ps -> Some (build (absolute p) (init ps))

let name p = match parts p with [] -> None | ps -> if last ps = ".." then None else Some (last ps)

let ext_of n =
  match String.rindex_opt n '.' with
  | Some k when k > 0 && k < String.length n - 1 -> Some (String.sub n (k + 1) (String.length n - k - 1))
  | _ -> None

let extension p = Option.bind (name p) ext_of

let stem_of n =
  match ext_of n with Some e -> String.sub n 0 (String.length n - String.length e - 1) | None -> n

let stem p = Option.map stem_of (name p)

let with_name n p =
  match name p with None -> p | Some _ -> ( match parent p with Some q -> join q n | None -> n)

let with_stem s p =
  match name p with
  | None -> p
  | Some n -> with_name (match ext_of n with Some e -> s ^ "." ^ e | None -> s) p

let with_extension e p =
  let e = if e <> "" && e.[0] = '.' then String.sub e 1 (String.length e - 1) else e in
  match name p with None -> p | Some n -> with_name (if e = "" then stem_of n else stem_of n ^ "." ^ e) p

let normal_parts p =
  let abs = absolute p in
  let st =
    List.fold_left
      (fun st x ->
        match (x, st) with
        | "..", y :: r when y <> ".." -> r
        | "..", _ -> if abs then st else ".." :: st
        | _ -> x :: st)
      [] (parts p)
  in
  (abs, List.rev st)

let normalize p = match normal_parts p with false, [] -> "." | abs, ps -> build abs ps

let relative_to base p =
  let ab, bs = normal_parts base and ap, ps = normal_parts p in
  let rec strip a b =
    match (a, b) with [], r -> Some r | x :: a, y :: b when x = y -> strip a b | _ -> None
  in
  if ab <> ap then None
  else match strip bs ps with Some [] -> Some "." | Some r -> Some (String.concat "/" r) | None -> None

let under base p = relative_to base p <> None

let seg_match pat s =
  let n = String.length pat and m = String.length s in
  let rec go i j star mark =
    if j < m && i < n && pat.[i] <> '*' && pat.[i] = s.[j] then go (i + 1) (j + 1) star mark
    else if i < n && pat.[i] = '*' then go (i + 1) j i j
    else if j < m && star >= 0 then go (star + 1) (mark + 1) star (mark + 1)
    else j >= m && i = n
  in
  (s = "" || s.[0] <> '.' || (pat <> "" && pat.[0] = '.')) && go 0 0 (-1) 0

(* Io.glob: Error folder if the folder of the fixed part cannot be read *)
let glob pattern ~list_dir ~is_dir ~is_link ~exists =
  let rec span = function
    | s :: r when not (String.contains s '*') -> let a, b = span r in (s :: a, b)
    | l -> ([], l)
  in
  let fixed, rest = span (parts pattern) in
  let base = build (absolute pattern) fixed in
  let fs d = if d = "" then "." else d in
  if rest = [] then Ok (if base <> "" && exists base then [ base ] else [])
  else
    match list_dir (fs base) with
    | None -> Error (fs base)
    | Some _ ->
      let results = Hashtbl.create 16 and seen = Hashtbl.create 16 in
      let add p = Hashtbl.replace results p () in
      let names d = Option.value ~default:[] (list_dir (fs d)) in
      let rec walk dir segs =
        let key = (dir, List.length segs) in
        if not (Hashtbl.mem seen key) then begin
          Hashtbl.replace seen key ();
          let each f = List.iter (fun n -> f n (join dir n)) (names dir) in
          let folder n p = n.[0] <> '.' && is_dir p && not (is_link p) in
          match segs with
          | [] -> if dir <> "" then add dir
          | [ "**" ] ->
            if dir <> "" then add dir;
            each (fun n p -> if n.[0] <> '.' then if folder n p then walk p segs else add p)
          | "**" :: r -> walk dir r; each (fun n p -> if folder n p then walk p segs)
          | s :: r when String.contains s '*' ->
            each (fun n p -> if seg_match s n then if r = [] then walk p [] else if is_dir p then walk p r)
          | s :: r ->
            let p = join dir s in
            if r = [] then (if exists p then walk p []) else if is_dir p then walk p r
        end
      in
      walk base rest;
      Ok (List.sort String.compare (Hashtbl.fold (fun k () l -> k :: l) results []))
