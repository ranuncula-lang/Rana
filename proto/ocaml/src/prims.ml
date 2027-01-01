(* The built-ins. Each is a tag (Value.op) that `call` and the functions after it take apart, so that none is called
   through a closure; only the evaluation of an argument that has no value yet goes back to the machine through one. *)
open Value

let force = Eval.force
let num = Coll.num
let flt t = match force t with Float f -> f | _ -> Diag.internal "not a Float"
let txt = Coll.text
let byt t = match force t with Bytes b -> b | _ -> Diag.internal "not a Bytes"
let arr t = match force t with Array a -> a | _ -> Diag.internal "not an Array"
let seed t = match force t with Seed s -> s | _ -> Diag.internal "not a Seed"
let fields t = match force t with Con (_, fs) -> fs | _ -> Diag.internal "not a record"
let int t = Num.trunc_b (num t) (* counts and sizes: truncated toward 0 *)
let idx t = match num t with Int i -> Some i | _ -> None (* positions *)
let text s = Rt.check_len (String.length s); Text s
let bytes s = Rt.check_len (String.length s); Bytes s
let err name vs = Rt.err_v (Rt.con name vs)

let digits_count n =
  if Big.signum n < 0 then 0
  else match Big.to_int_opt n with Some k when k <= 100000 -> k | _ -> Rt.out_of_memory ()

(* ---- Float ---- *)
let canon x = if Float.is_nan x then Float.nan else x
let float x = Float (canon x)

(* C's pow gives 1 where Java's and JavaScript's give NaN *)
let pow a b = if Float.is_nan b || (Float.abs a = 1. && Float.abs b = infinity) then nan else a ** b
let whole x = Float.is_nan x || Float.abs x = infinity || Float.floor x = x

let round_even x =
  if whole x then x
  else
    let f = Float.floor x in
    let d = x -. f in
    let r = if d < 0.5 || (d = 0.5 && Float.rem f 2. = 0.) then f else f +. 1. in
    Float.copy_sign r x

let round_away x =
  if whole x then x
  else
    let a = Float.abs x in
    let f = Float.floor a in
    Float.copy_sign (if a -. f >= 0.5 then f +. 1. else f) x

let total_key x =
  let k = Int64.bits_of_float x in
  if k < 0L then Int64.logxor k Int64.max_int else k

let float_to_fixed n x =
  if Float.is_nan x || Float.abs x = infinity then Float_text.repr x
  else
    let body = Num.to_fixed (digits_count n) (Num.of_float (Float.abs x)) in
    if x < 0. && String.exists (fun c -> c >= '1' && c <= '9') body then "-" ^ body else body

(* ---- randomness: concatenate k 64-bit values, with rejection (reference "Random numbers") ---- *)
let two64 = Big.shift_left Big.one 64

let random_int lo hi s =
  let lo, hi = if Big.compare lo hi > 0 then (hi, lo) else (lo, hi) in
  let n = Big.add (Big.sub hi lo) Big.one in
  let k = (Big.bit_length n + 63) / 64 in
  let total = Big.shift_left Big.one (64 * k) in
  let limit = Big.sub total (Big.rem total n) in
  let rec draw i x s =
    if i = k then (x, s)
    else
      let v, s = Xoshiro.next s in
      let v = Big.of_int64 v in
      draw (i + 1) (Big.add (Big.shift_left x 64) (if Big.signum v < 0 then Big.add v two64 else v)) s
  in
  let rec go s =
    let x, s = draw 0 Big.zero s in
    if Big.compare x limit < 0 then (Big.add lo (Big.rem x n), s) else go s
  in
  go s

(* ---- Io ---- *)
let sys_err path : Platform.sys_err -> value = function
  | Not_found_ -> Rt.con "FileNotFound" [ Text path ]
  | Denied -> Rt.con "PermissionDenied" [ Text path ]
  | Other m -> Rt.io_error m

let result path r ok = match r with Ok x -> Rt.ok (ok x) | Error e -> Rt.err_v (sys_err path e)

(* a line of standard input without its \n or \r\n *)
let chomp s =
  if String.ends_with ~suffix:"\r\n" s then String.sub s 0 (String.length s - 2)
  else if String.ends_with ~suffix:"\n" s then String.sub s 0 (String.length s - 1)
  else s

let chomp_lf s = if String.ends_with ~suffix:"\n" s then String.sub s 0 (String.length s - 1) else s

(* Test.run-io: run a computation with these lines as standard input and give the lines it wrote *)
let run_io lines comp =
  let input = String.concat "" (List.map (fun t -> txt t ^ "\n") (Eval.items lines)) in
  let pos = ref 0 and buf = Buffer.create 64 in
  let rest stop = let s = String.sub input !pos (stop - !pos) in pos := stop; s in
  let out = !Rt.out and err = !Rt.err and line = !Rt.read_line and all = !Rt.read_all in
  Rt.out := Buffer.add_string buf;
  Rt.err := ignore;
  Rt.read_line :=
    (fun () -> match String.index_from_opt input !pos '\n' with Some e -> Some (rest (e + 1)) | None -> None);
  Rt.read_all := (fun () -> rest (String.length input));
  let restore () = Rt.out := out; Rt.err := err; Rt.read_line := line; Rt.read_all := all in
  let v = Fun.protect ~finally:restore (fun () -> Eval.run_eff comp Stdio_base) in
  let written = Buffer.contents buf in
  let lines = if written = "" then [] else String.split_on_char '\n' (chomp_lf written) in
  Rt.pair { v = Rt.texts lines; m = 0 } { v; m = 0 }

(* ---- strict-deep ---- *)
let deep_calls = ref 0

(* a value already visited is marked with the number of this call *)
let rec deep_visit mark t =
  match t.v with
  | Ind (_, m) when m = mark -> None
  | Ind (u, _) -> deep_visit mark u
  | v -> t.v <- Ind ({ v; m = 0 }, mark); Some v

let rec deep mark = function
  | [] -> ()
  | t :: work -> (
    ignore (force t);
    match deep_visit mark t with
    | Some (Con (_, fs) | Array fs) -> deep mark (Array.fold_right List.cons fs work)
    | Some (Tree t) -> deep mark (List.fold_right (fun (k, v) l -> k :: v :: l) (Coll.to_list t) work)
    | _ -> deep mark work)

(* ---- Text ---- *)
let maybe_t = function None -> !Rt.none | Some s -> Rt.some_v (text s)

let join sep parts =
  Rt.check_alloc (List.fold_left (fun n x -> n +. float_of_int (String.length x + String.length sep)) 0. parts);
  text (String.concat sep parts)

let repeat n s =
  if Big.signum n <= 0 || s = "" then Text ""
  else begin
    let size = Big.to_float n *. float_of_int (String.length s) in
    Rt.check_alloc size;
    if size > 536870912. || size > float_of_int Sys.max_string_length then Rt.out_of_memory ()
    else begin
      let m = String.length s in
      let b = Bytes.create (int_of_float size) in
      for i = 0 to (Bytes.length b / m) - 1 do Bytes.blit_string s 0 b (i * m) m done;
      Text (Bytes.unsafe_to_string b)
    end
  end

let pad f w fill s =
  if Big.signum w <= 0 || fill = "" then Text s
  else begin
    let len = Grapheme.length s in
    if Big.compare w (Big.of_int len) <= 0 then Text s
    else begin
      let per = float_of_int (String.length fill) /. float_of_int (max 1 (Grapheme.length fill)) in
      Rt.check_alloc (float_of_int (String.length s) +. ((Big.to_float w -. float_of_int len) *. per));
      match Big.to_int_opt w with Some w when w < 1 lsl 28 -> text (f w fill s) | _ -> Rt.out_of_memory ()
    end
  end

let from_code_points items =
  let b = Buffer.create 64 in
  let add t =
    match force t with
    | Int n when n >= 0 && n <= 0x10ffff && not (n >= 0xd800 && n <= 0xdfff) ->
      Cp.add b n; Rt.check_len (Buffer.length b); true
    | _ -> false
  in
  if List.for_all add items then Rt.ok (text (Buffer.contents b)) else err "OutOfRange" []

let bytes_of items =
  let b = Buffer.create 64 in
  let low8 t =
    match num t with
    | Int i -> i land 255
    | n -> Int64.to_int (Int64.logand (Big.to_int64_wrap (Num.trunc_b n)) 255L)
  in
  List.iter (fun t -> Buffer.add_char b (Char.chr (low8 t))) items;
  bytes (Buffer.contents b)

let concat_bytes sep f b = String.concat sep (List.map (fun c -> f (Char.code c)) (List.of_seq (String.to_seq b)))

let of_hex s =
  if String.length s mod 2 <> 0 || not (Lexer.string_forall Numlit.is_hex s) then err "InvalidNumber" []
  else
    let d i = Numlit.digit s.[i] in
    Rt.ok (bytes (String.init (String.length s / 2) (fun i -> Char.chr ((d (2 * i) * 16) + d ((2 * i) + 1)))))

(* ---- Url, Time ---- *)
let url_error f = try f () with Url_fns.Bad m -> err "InvalidUrl" [ Text m ]
let time_error f = try f () with Time_fns.Bad m -> err "InvalidTime" [ Text m ]

let url_parse s =
  let u = Url_fns.parse s in
  let port = match u.port with None -> !Rt.none | Some d -> Rt.some_v (Num.of_big (Big.parse d)) in
  let query = Rt.list (List.map (fun (k, v) -> Rt.pair { v = Text k; m = 0 } { v = Text v; m = 0 }) u.query) in
  Rt.ok (Rt.con "Url.Url" [ Text u.scheme; Text u.host; port; Text u.path; query; Rt.maybe_text u.fragment ])

let url_write f =
  let maybe g t = match fields t with [| x |] -> Some (g x) | _ -> None in
  let pair t = let k, v = Coll.to_pair t in (txt k, txt v) in
  text
    (Url_fns.write
       { scheme = txt f.(0); host = txt f.(1); port = maybe (fun x -> Num.show (num x)) f.(2); path = txt f.(3);
         query = List.map pair (Eval.items f.(4)); fragment = maybe txt f.(5) })

let date_time off ms =
  let f = Time_fns.of_ms off ms in
  Rt.con "Time.DateTime"
    (Num.of_big f.year :: List.map (fun x -> Int x) [ f.month; f.day; f.hour; f.minute; f.second; f.ms ])

(* ---- Regex ---- *)
let engines : (string, (Rx.engine, string) result) Hashtbl.t = Hashtbl.create 16

let engine pat =
  match Hashtbl.find_opt engines pat with
  | Some e -> e
  | None ->
    let e = try Ok (!Rx.make pat) with Rx.Error m -> Error m in
    Hashtbl.replace engines pat e;
    e

let () = Desugar.regex_error := fun pat -> match engine pat with Ok _ -> None | Error m -> Some m

let re t =
  match force t with
  | Regex pat -> (
    match engine pat with Ok e -> e | Error m -> Diag.internal ("an invalid pattern in a Regex: " ^ m))
  | _ -> Diag.internal "not a Regex"

let named_groups l =
  Rt.some_v (Tree (Coll.of_sorted (List.map (fun (k, v) -> ({ v = Text k; m = 0 }, { v = Text v; m = 0 })) l)))

(* ---- the host operations of Io ---- *)
let unit_ () = !Rt.unit

let glob pat =
  match
    if !Platform.bare <> None then Error pat else
    Path_fns.glob pat ~list_dir:Platform.glob_names ~is_dir:Platform.is_dir ~is_link:!Platform.lstat_link
      ~exists:Platform.exists
  with
  | Ok l -> Rt.ok (Rt.texts l)
  | Error dir -> (
    match Platform.names_in dir with Error e -> Rt.err_v (sys_err dir e) | Ok _ -> Rt.err_v (Rt.io_error dir))

let program prog a =
  let args = List.map txt (Eval.items a.(1)) in
  let input = txt a.(2) in
  result prog
    (Platform.attempt prog (fun () -> !Platform.run_program prog args input))
    (fun (code, out, err) -> Rt.con "Run" [ Int code; Text (Cp.decode_lossy out); Text (Cp.decode_lossy err) ])

(* the arguments of Platform.http_send from the fields of a Request, and the value of its result *)
let http_request f =
  let header t = let p = fields t in let k = txt p.(0) in (k, txt p.(1)) in
  let meth = txt f.(0) in
  let url = txt f.(1) in
  let headers = List.map header (Eval.items f.(2)) in
  (meth, url, headers, byt f.(3))

let http_result = function
  | Ok (status, headers, body) ->
    let pair (k, v) = Rt.pair (done_ (Text k)) (done_ (Text v)) in
    Rt.ok (Rt.con "Response" [ Int status; Rt.list (List.map pair headers); Bytes body ])
  | Error m -> Rt.err_v (Rt.con "NetworkError" [ Text m ])

let http_send f =
  let meth, url, headers, body = http_request f in
  http_result (!Platform.http_send meth url headers body)

let http = { key = "Http.send"; fails = false; stdio = false; run = Http_send }

let random_seed () =
  let s = Xoshiro.of_bytes (!Platform.random_bytes 32) in
  Seed (if Array.for_all (( = ) 0L) s then Xoshiro.seed_of 0L else s)

(* ---- a built-in as a value ---- *)
let missing name = Diag.runtime_code "R0998" (Printf.sprintf "the built-in `%s` is not part of this prototype" name)

let action_of name op =
  let stdio =
    match op with
    | Io_print | Io_println | Io_eprint | Io_eprintln | Io_read_line | Io_read_all -> true
    | _ -> false
  in
  let fails =
    match op with
    | Io_read_file | Io_read_bytes | Io_write_bytes | Io_write_file | Io_run | Io_list_dir | Io_remove_file
    | Io_make_dir | Io_glob | Io_real_path -> true
    | _ -> false
  in
  { key = name; fails; stdio; run = op }

(* the names of values of `(has ...)` types carry numbers *)
let dynamic name =
  match String.index_opt name ':' with
  | Some k when String.starts_with ~prefix:"#has-" name ->
    let arg = String.sub name (k + 1) (String.length name - k - 1) in
    Some
      (match String.sub name 0 k with
      | "#has-get" -> { name; parity = 1; strict_args = 1; op = Has_get (int_of_string arg) }
      | "#has-pack" -> { name; parity = int_of_string arg; strict_args = 0; op = Has_pack }
      | _ ->
        let ix = List.filter_map int_of_string_opt (String.split_on_char ',' arg) in
        { name; parity = 1; strict_args = 1; op = Has_narrow ix })
  | _ -> None

let self name parity op =
  { v = Prim ({ name; parity; strict_args = Prim_sigs.strict_bits name parity; op }, Rt.no_args); m = 0 }

let range = self "List.range" 2 List_range
let range_until = self "#List.range-until" 2 List_range_until
let list_map = self "#List.map" 2 List_map
let list_filter = self "#List.filter" 2 List_filter
let list_unique = self "#List.unique" 3 List_unique

(* ---- the built-ins ---- *)
let bool = Rt.bool
let n2 f a = let x = num a.(0) in f x (num a.(1))
let cmp a = let x = num a.(0) in Num.compare x (num a.(1))
let text_cmp a = let x = txt a.(0) in String.compare x (txt a.(1))

(* The numbers from a.(0) up to a.(1), or to the one before it (less = 1). Up to 32 elements are made at once: making
   them cannot fail, and it costs less than a thunk for the rest of the list after each. f is the built-in itself *)
let range_from f less a =
  let x = num a.(0) and stop = num a.(1) in
  match (x, stop) with
  | Int lo, Int stop when lo < max_int - 32 ->
    let last = stop - less in (* an Int is never min_int *)
    if lo > last then !Rt.nil
    else begin
      let hi = min last (lo + 31) in
      let l = ref { v = !Rt.nil; m = 0 } in
      if hi < last then l := Coll.app2 f { v = Int (hi + 1); m = 0 } a.(1);
      for i = hi downto lo + 1 do l := { v = Rt.cons { v = Int i; m = 0 } !l; m = 0 } done;
      Rt.cons a.(0) !l
    end
  | _ ->
    if Num.compare x stop > -less then !Rt.nil else Rt.cons a.(0) (Coll.app2 f { v = Num.add x Num.one; m = 0 } a.(1))

let rec unique c seen l =
  match force l with
  | Con (_, [| h; t |]) ->
    if Coll.has c h seen then unique c seen t
    else
      let seen = Coll.insert c Old h Rt.unit_th seen in
      Rt.cons h (Coll.lazy_app list_unique [| c; { v = Tree seen; m = 0 }; t |])
  | _ -> !Rt.nil

(* the value of t to the rest r of a built-in, here if t has one already *)
let rec need t r =
  match t.v with
  | Ind (u, _) -> need u r
  | Delay _ | Later _ | Blackhole -> Tail_need (t, r)
  | v -> resume r v

and resume r v =
  match r with
  | Items (acc, op, a) -> ( match v with Con (_, [| h; t |]) -> need t (Items (h :: acc, op, a)) | _ -> with_items op a (List.rev acc))
  | Join (sep, acc) -> (
    match v with Con (_, [| h; t |]) -> need h (Join_item (sep, acc, t)) | _ -> need sep (Join_end acc))
  | Join_item (sep, acc, t) -> (
    match v with Text s -> need t (Join (sep, s :: acc)) | _ -> Diag.internal "not a Text")
  | Join_end acc -> ( match v with Text sep -> join sep (List.rev acc) | _ -> Diag.internal "not a Text")
  | Filter (f, p) -> ( match v with Con (_, [| h; t |]) -> Tail_call (p, [| h |], Filter_item (f, p, h, t)) | _ -> !Rt.nil)
  | Filter_item (f, p, h, t) ->
    if Coll.to_bool v then Rt.cons h (Coll.app2 list_filter f t) else need t (Filter (f, p))
  | Fold (f, acc) -> ( match v with Con (_, [| h; t |]) -> need f (Fold_fn (acc, h, t)) | _ -> Tail_force acc)
  | Fold_fn (acc, h, t) -> Tail_call (v, [| acc; h |], Fold_item ({ v; m = 0 }, t))
  | Fold_item (f, t) -> need t (Fold (f, { v; m = 0 }))
  | Length n -> ( match v with Con (_, [| _; t |]) -> need t (Length (n + 1)) | _ -> Int n)
  | Reverse acc -> ( match v with Con (_, [| h; t |]) -> need t (Reverse (Rt.cons h { v = acc; m = 0 })) | _ -> acc)
  | Redo (act, a) -> Io_act (act, a)

(* the built-ins that begin by reading a whole list *)
and with_items op a l =
  match op with
  | Array_of -> Array (Array.of_list l)
  | List_concat -> Rt.list_of (List.concat_map Eval.items l)
  | List_sort_by -> Rt.list_of (Coll.sort a.(0) l)
  | List_best -> (
    let o = Coll.small a.(1) in
    match l with [] -> !Rt.none | x :: r -> Rt.some (Coll.best a.(0) o r x))
  | List_back_info ->
    let n = Coll.small a.(0) in
    let len = List.length l in
    Rt.pair { v = Int len; m = 0 } { v = Rt.list_of (Coll.drop (len - n) l); m = 0 }
  | Map_from_list_with -> Tree (Coll.add_pairs a.(0) (With a.(1)) l Leaf)
  | Map_from_list -> Tree (Coll.add_pairs a.(0) New l Leaf)
  | Set_from_list -> Tree (Coll.add_keys a.(0) l Leaf)
  | Text_from_code_points -> from_code_points l
  | Bytes_of -> bytes_of l
  | Path_join_all -> text (Path_fns.join_all (List.map txt l))
  | _ -> Diag.internal "with_items"

let tree = Coll.tree
let float1 f a = float (f (flt a.(0)))

(* the operations on numbers, lists, maps and sets, and what the compiler puts into programs *)
let rec call op a =
  match op with
  | Num_add -> let x = num a.(0) in Num.add x (num a.(1))
  | Num_sub -> let x = num a.(0) in Num.sub x (num a.(1))
  | Num_mul -> let x = num a.(0) in Num.mul x (num a.(1))
  | Num_eq_is -> bool (cmp a = 0)
  | Num_lt_is -> bool (cmp a < 0)
  | Num_gt_is -> bool (cmp a > 0)
  | Num_le_is -> bool (cmp a <= 0)
  | Num_ge_is -> bool (cmp a >= 0)
  | Num_compare -> Rt.order (cmp a)
  | Strict -> Tail_force a.(1)
  | Has_get i -> Tail_force (arr a.(0)).(i)
  | Has_pack -> Array (Array.copy a)
  | Has_narrow ix -> let d = arr a.(0) in Array (Array.of_list (d.(0) :: List.map (fun i -> d.(i)) ix))
  | Make info -> Con (info, a)
  | Perform key -> Io_op (key, a)
  | Act act -> Io_act (act, a)
  | Resume -> ( match a.(0).v with Resumption r -> Io_resume (r, a.(1)) | _ -> Diag.internal "resume")
  | Eff_pure -> Io_pure a.(0)
  | Eff_then -> Io_then (a.(0), a.(1))
  | Eff_add_io -> Tail_force a.(0)
  | All_io -> Io_all a.(0)
  | Eff_run -> Tail_run a.(0)
  | List_range -> range_from range 0 a
  | List_range_until -> range_from range_until 1 a
  | List_map -> (
    match force a.(1) with
    | Con (_, [| h; t |]) -> Rt.cons (Coll.app1 a.(0) h) (Coll.app2 list_map a.(0) t)
    | _ -> !Rt.nil)
  | List_filter -> let p = force a.(0) in need a.(1) (Filter (a.(0), p))
  | List_fold ->
    let l = a.(2) in
    a.(2) <- Rt.unit_th; (* so that the head of a long list is not kept alive *)
    need l (Fold (a.(0), a.(1)))
  | List_length -> need a.(0) (Length 0)
  | List_reverse -> need a.(0) (Reverse !Rt.nil)
  | List_unique -> unique a.(0) (tree a.(1)) a.(2)
  | Text_join -> need a.(1) (Join (a.(0), []))
  | List_sort_by | List_back_info | Map_from_list | Set_from_list -> need a.(1) (Items ([], op, a))
  | List_best | Map_from_list_with -> need a.(2) (Items ([], op, a))
  | List_concat | Array_of | Text_from_code_points | Bytes_of | Path_join_all -> need a.(0) (Items ([], op, a))
  | Map_empty | Set_empty -> Tree Leaf
  | Map_singleton -> Tree (Coll.node a.(0) a.(1) Leaf Leaf)
  | Map_insert_with -> Tree (Coll.insert a.(0) (With a.(1)) a.(2) a.(3) (tree a.(4)))
  | Map_insert -> Tree (Coll.insert a.(0) New a.(1) a.(2) (tree a.(3)))
  | Map_remove | Set_remove -> Tree (Coll.remove a.(0) a.(1) (tree a.(2)))
  | Map_update -> (
    let t = tree a.(3) in
    let cur = Coll.maybe (Coll.find a.(0) a.(2) t) in
    match Eval.apply (force a.(1)) [| { v = cur; m = 0 } |] with
    | Con (_, [| v |]) -> Tree (Coll.insert a.(0) New a.(2) v t)
    | _ -> Tree (Coll.remove a.(0) a.(2) t))
  | Map_get -> Coll.maybe (Coll.find a.(0) a.(1) (tree a.(2)))
  | Map_has_is | Set_has_is -> bool (Coll.has a.(0) a.(1) (tree a.(2)))
  | Map_size | Set_size -> Int (Coll.size (tree a.(0)))
  | Map_to_pairs -> Rt.list (List.map (fun (k, v) -> Rt.pair k v) (Coll.to_list (tree a.(0))))
  | Map_keys | Set_to_list -> Rt.list_of (List.map fst (Coll.to_list (tree a.(0))))
  | Map_values -> Rt.list_of (List.map snd (Coll.to_list (tree a.(0))))
  | Map_map -> Tree (Coll.map_values a.(0) (tree a.(1)))
  | Map_map_with_key -> Tree (Coll.map_entries a.(0) (tree a.(1)))
  | Map_filter_with_key -> let p = force a.(0) in Tree (Coll.filter p Both (tree a.(1)))
  | Map_filter -> let p = force a.(0) in Tree (Coll.filter p Val (tree a.(1)))
  | Map_union_with -> Tree (Coll.add_entries a.(0) (With_old a.(1)) (Coll.to_list (tree a.(3))) (tree a.(2)))
  | Set_singleton -> Tree (Coll.node a.(0) Rt.unit_th Leaf Leaf)
  | Set_insert -> Tree (Coll.insert a.(0) Old a.(1) Rt.unit_th (tree a.(2)))
  | Set_union -> Tree (Coll.merge a.(0) ~left:true ~right:true ~both:true (tree a.(1)) (tree a.(2)))
  | Set_intersection -> Tree (Coll.merge a.(0) ~left:false ~right:false ~both:true (tree a.(1)) (tree a.(2)))
  | Set_difference -> Tree (Coll.merge a.(0) ~left:true ~right:false ~both:false (tree a.(1)) (tree a.(2)))
  | Set_subset_is ->
    let x = tree a.(1) and y = tree a.(2) in
    bool (Coll.size x <= Coll.size y && Coll.all_in a.(0) (Coll.to_list x) y)
  | Set_filter -> let p = force a.(0) in Tree (Coll.filter p Key (tree a.(1)))
  | Set_fold -> let l = Coll.to_list (tree a.(2)) in Tail_force (Coll.fold_keys a.(0) l a.(1))
  | Text_concat ->
    let x = txt a.(0) in
    let y = txt a.(1) in
    Rt.check_len (String.length x + String.length y);
    Text (x ^ y)
  | Text_eq_is -> bool (let x = txt a.(0) in String.equal x (txt a.(1)))
  | Text_compare -> Rt.order (text_cmp a)
  | Text_length -> Int (Grapheme.length (txt a.(0)))
  | Array_get -> (
    let xs = arr a.(1) in
    match idx a.(0) with Some i when i >= 0 && i < Array.length xs -> Rt.some xs.(i) | _ -> !Rt.none)
  | Num_to_text -> text (Num.show (num a.(0)))
  | _ -> call_data op a

(* numbers and data *)
and call_data op a =
  match op with
  | Num_divide -> n2 Num.div a
  | Num_quot -> n2 (fun x y -> if Num.is_zero y then Num.zero else fst (Num.ediv x y)) a
  | Num_mod -> let x = num a.(0) in let y = num a.(1) in if Num.is_zero y then Num.zero else snd (Num.ediv x y)
  | Num_checked_div -> n2 (fun x y -> if Num.is_zero y then err "DivisionByZero" [] else Rt.ok (Num.div x y)) a
  | Num_checked_mod -> n2 (fun x y -> if Num.is_zero y then err "DivisionByZero" [] else Rt.ok (snd (Num.ediv x y))) a
  | Num_pow ->
    let x = num a.(0) in
    let e = Num.trunc_b (num a.(1)) in
    (* the size of the result is estimated before it is made *)
    if Big.bit_length e <= 40 && not (Num.is_zero x) then
      Rt.check_alloc
        (float_of_int (Big.bit_length (Num.num x) + Big.bit_length (Num.den x)) *. Float.abs (Big.to_float e) /. 8.);
    Num.pow x e ~too_big:Rt.out_of_memory
  | Num_neg -> Num.neg (num a.(0))
  | Num_to_float -> Float (Num.to_float (num a.(0)))
  | Num_to_fixed -> n2 (fun n x -> text (Num.to_fixed (digits_count (Num.trunc_b n)) x)) a
  | Num_integer_is -> bool (Num.is_int (num a.(0)))
  | Num_numerator -> Num.of_big (Num.num (num a.(0)))
  | Num_denominator -> Num.of_big (Num.den (num a.(0)))
  | Num_trunc -> Num.trunc (num a.(0))
  | Num_floor -> Num.floor (num a.(0))
  | Num_ceil -> Num.ceil (num a.(0))
  | Num_round -> Num.round ~even:true (num a.(0))
  | Num_round_away -> Num.round ~even:false (num a.(0))
  | Text_lt_is -> bool (text_cmp a < 0)
  | Text_gt_is -> bool (text_cmp a > 0)
  | Text_le_is -> bool (text_cmp a <= 0)
  | Text_ge_is -> bool (text_cmp a >= 0)
  | Test_eq_reason -> text (Printf.sprintf "%s: actual %s, expected %s" (txt a.(0)) (txt a.(1)) (txt a.(2)))
  | Text_get -> maybe_t (Option.bind (idx a.(0)) (Text_fns.nth (txt a.(1))))
  | Text_slice -> (
    match (idx a.(0), idx a.(1)) with Some x, Some y -> maybe_t (Text_fns.slice (txt a.(2)) x y) | _ -> !Rt.none)
  | Text_code_points -> Rt.list (List.map (fun c -> Int c) (Array.to_list (Cp.array (txt a.(0)))))
  | Text_to_num -> (
    match Numlit.parse (txt a.(0)) with
    | N q -> Rt.ok q
    | Too_big -> err "OutOfRange" []
    | _ -> err "InvalidNumber" [])
  | Text_split -> let sep = txt a.(0) in Rt.texts (Text_fns.split sep (txt a.(1)))
  | Text_lines -> Rt.texts (Text_fns.lines (txt a.(0)))
  | Text_words -> Rt.texts (Text_fns.words (txt a.(0)))
  | Text_graphemes ->
    let s = txt a.(0) in
    (* the list is about a hundred bytes a cluster: checked before it is made *)
    Rt.check_alloc (float_of_int (Grapheme.length s) *. 100.);
    Rt.texts (Text_fns.graphemes s)
  | Text_trim -> text (Text_fns.trim_end (Text_fns.trim_start (txt a.(0))))
  | Text_trim_start -> text (Text_fns.trim_start (txt a.(0)))
  | Text_trim_end -> text (Text_fns.trim_end (txt a.(0)))
  | Text_upper -> text (Text_fns.upper (txt a.(0)))
  | Text_lower -> text (Text_fns.lower (txt a.(0)))
  | Text_starts_with_is -> let x = txt a.(0) in bool (Text_fns.starts_with x (txt a.(1)))
  | Text_ends_with_is -> let x = txt a.(0) in bool (Text_fns.ends_with x (txt a.(1)))
  | Text_contains_is -> let x = txt a.(0) in bool (Text_fns.contains x (txt a.(1)))
  | Text_index_of -> (
    let x = txt a.(0) in
    match Text_fns.index_of x (txt a.(1)) with None -> !Rt.none | Some i -> Rt.some_v (Int i))
  | Text_replace ->
    let from = txt a.(0) in
    let s = txt a.(2) in
    if from = "" then Text s else join (txt a.(1)) (Text_fns.split from s)
  | Text_repeat -> let n = int a.(0) in repeat n (txt a.(1))
  | Text_reverse -> text (Text_fns.reverse (txt a.(0)))
  | Text_pad_start -> pad Text_fns.pad_start (int a.(0)) (txt a.(1)) (txt a.(2))
  | Text_pad_end -> pad Text_fns.pad_end (int a.(0)) (txt a.(1)) (txt a.(2))
  | Text_empty_is -> bool (txt a.(0) = "")
  | Text_quote -> text (Text_fns.quote (txt a.(0)))
  | Inspect_field -> text (Text_fns.show_field (txt a.(0)))
  | Array_empty -> Array [||]
  | Array_push -> Array (Array.append (arr a.(1)) [| a.(0) |])
  | Array_set -> (
    let xs = arr a.(2) in
    match idx a.(0) with
    | Some i when i >= 0 && i < Array.length xs ->
      let c = Array.copy xs in
      c.(i) <- a.(1);
      Rt.some_v (Array c)
    | _ -> !Rt.none)
  | Array_length -> Int (Array.length (arr a.(0)))
  | Array_to_list -> Rt.list_of (Array.to_list (arr a.(0)))
  | Bytes_length -> Int (String.length (byt a.(0)))
  | Bytes_get -> (
    let b = byt a.(1) in
    match idx a.(0) with
    | Some i when i >= 0 && i < String.length b -> Rt.some_v (Int (Char.code b.[i]))
    | _ -> !Rt.none)
  | Bytes_slice -> (
    let b = byt a.(2) in
    match (idx a.(0), idx a.(1)) with
    | Some x, Some y when x >= 0 && x <= y && y <= String.length b -> Rt.some_v (bytes (String.sub b x (y - x)))
    | _ -> !Rt.none)
  | Bytes_concat ->
    let x = byt a.(0) in
    let y = byt a.(1) in
    Rt.check_len (String.length x + String.length y);
    Bytes (x ^ y)
  | Bytes_to_nums -> Rt.list (List.map (fun c -> Int (Char.code c)) (List.of_seq (String.to_seq (byt a.(0)))))
  | Bytes_of_text -> bytes (txt a.(0))
  | Bytes_to_text -> let b = byt a.(0) in if Platform.valid b then Rt.ok (text b) else err "InvalidUtf8" []
  | Bytes_to_hex -> text (concat_bytes "" (Printf.sprintf "%02x") (byt a.(0)))
  | Bytes_of_hex -> of_hex (txt a.(0))
  | Bytes_eq_is -> bool (let x = byt a.(0) in String.equal x (byt a.(1)))
  | Bytes_compare -> Rt.order (let x = byt a.(0) in String.compare x (byt a.(1)))
  | Bytes_inspect -> text ("Bytes.of [" ^ concat_bytes " " string_of_int (byt a.(0)) ^ "]")
  | Strict_deep ->
    incr deep_calls;
    deep !deep_calls [ a.(0) ];
    Tail_force a.(0)
  | Debug_trace -> !Rt.err (txt a.(0) ^ "\n"); Tail_force a.(1)
  | Json_num (digits, e10, neg) -> Json_fns.number digits e10 neg
  | Extern_call key -> Extern.call (Extern.find key) a
  | Missing name -> missing name
  | _ -> call_float op a

and call_float op a =
  match op with
  | Float_add -> let x = flt a.(0) in float (x +. flt a.(1))
  | Float_sub -> let x = flt a.(0) in float (x -. flt a.(1))
  | Float_mul -> let x = flt a.(0) in float (x *. flt a.(1))
  | Float_div -> let x = flt a.(0) in float (x /. flt a.(1))
  | Float_mod -> let x = flt a.(0) in let q = Float.abs (flt a.(1)) in float (x -. (q *. Float.floor (x /. q)))
  | Float_pow | Math_pow -> let x = flt a.(0) in float (pow x (flt a.(1)))
  (* ~ and abs change only the sign bit *)
  | Float_neg -> Float (Int64.float_of_bits (Int64.logxor (Int64.bits_of_float (flt a.(0))) Int64.min_int))
  | Float_abs -> Float (Int64.float_of_bits (Int64.logand (Int64.bits_of_float (flt a.(0))) Int64.max_int))
  | Float_eq_is -> let x = flt a.(0) in bool (x = flt a.(1))
  | Float_lt_is -> let x = flt a.(0) in bool (x < flt a.(1))
  | Float_gt_is -> let x = flt a.(0) in bool (x > flt a.(1))
  | Float_le_is -> let x = flt a.(0) in bool (x <= flt a.(1))
  | Float_ge_is -> let x = flt a.(0) in bool (x >= flt a.(1))
  | Float_to_text -> text (Float_text.repr (flt a.(0)))
  | Float_inspect -> text (Float_text.show (flt a.(0)))
  | Float_to_fixed -> let n = int a.(0) in text (float_to_fixed n (flt a.(1)))
  | Float_to_num -> Num.of_float (flt a.(0))
  | Float_nan -> Float Float.nan
  | Float_inf -> Float infinity
  | Float_total_compare -> let x = flt a.(0) in Rt.order (Int64.compare (total_key x) (total_key (flt a.(1))))
  | Math_sqrt -> float1 sqrt a
  | Math_exp -> float1 exp a
  | Math_log -> float1 log a
  | Math_sin -> float1 sin a
  | Math_cos -> float1 cos a
  | Math_tan -> float1 tan a
  | Math_pi -> Float 0x1.921fb54442d18p+1
  | Math_e -> Float 2.718281828459045
  | Math_floor -> float1 Float.floor a
  | Math_ceil -> float1 Float.ceil a
  | Math_round -> float1 round_even a
  | Math_round_away -> float1 round_away a
  | Random_seed_of -> Seed (Xoshiro.seed_of (Big.to_int64_wrap (int a.(0))))
  | Random_int ->
    let n, s = random_int (int a.(0)) (int a.(1)) (seed a.(2)) in
    Rt.pair { v = Num.of_big n; m = 0 } { v = Seed s; m = 0 }
  | Random_float -> let x, s = Xoshiro.float (seed a.(0)) in Rt.pair { v = Float x; m = 0 } { v = Seed s; m = 0 }
  | _ -> call_format op a

(* Json, Url, Time, Path, Regex *)
and call_format op a =
  match op with
  | Json_parse -> Json_fns.parse (txt a.(0))
  | Json_write -> text (Json_fns.write (force a.(0)) false)
  | Json_write_pretty -> text (Json_fns.write (force a.(0)) true)
  | Json_of_float -> Json_fns.of_float (flt a.(0))
  | Url_parse -> let s = txt a.(0) in url_error (fun () -> url_parse s)
  | Url_write -> url_write (fields a.(0))
  | Url_segments -> Rt.texts (Url_fns.segments (txt a.(0)))
  | Url_encode -> text (Url_fns.encode (txt a.(0)))
  | Url_decode -> let s = txt a.(0) in url_error (fun () -> Rt.ok (text (Url_fns.decode s)))
  | Time_of_ms -> n2 date_time a
  | Time_to_ms ->
    let f = Array.map num (fields a.(1)) in
    time_error (fun () ->
        Rt.ok (Time_fns.to_ms (num a.(0)) (Time_fns.fields f.(0) f.(1) f.(2) f.(3) f.(4) f.(5) f.(6))))
  | Time_weekday -> let f = fields a.(0) in Int (Time_fns.weekday (num f.(0)) (num f.(1)) (num f.(2)))
  | Time_parse_iso -> let s = txt a.(0) in time_error (fun () -> Rt.ok (Time_fns.parse_iso s))
  | Time_write_iso -> n2 (fun off ms -> text (Time_fns.write_iso off ms)) a
  | Path_join -> let x = txt a.(0) in text (Path_fns.join x (txt a.(1)))
  | Path_split -> Rt.texts (Path_fns.split (txt a.(0)))
  | Path_parent -> Rt.maybe_text (Path_fns.parent (txt a.(0)))
  | Path_name -> Rt.maybe_text (Path_fns.name (txt a.(0)))
  | Path_stem -> Rt.maybe_text (Path_fns.stem (txt a.(0)))
  | Path_extension -> Rt.maybe_text (Path_fns.extension (txt a.(0)))
  | Path_with_name -> let x = txt a.(0) in text (Path_fns.with_name x (txt a.(1)))
  | Path_with_stem -> let x = txt a.(0) in text (Path_fns.with_stem x (txt a.(1)))
  | Path_with_extension -> let x = txt a.(0) in text (Path_fns.with_extension x (txt a.(1)))
  | Path_absolute_is -> bool (Path_fns.absolute (txt a.(0)))
  | Path_normalize -> text (Path_fns.normalize (txt a.(0)))
  | Path_relative_to -> let x = txt a.(0) in Rt.maybe_text (Path_fns.relative_to x (txt a.(1)))
  | Path_under_is -> let x = txt a.(0) in bool (Path_fns.under x (txt a.(1)))
  | Regex_pattern -> ( match force a.(0) with Regex s -> Text s | _ -> Diag.internal "not a Regex")
  | Regex_checked -> Regex (txt a.(0))
  | Regex_compile -> (
    let s = txt a.(0) in
    match engine s with Ok _ -> Rt.ok (Regex s) | Error m -> Rt.err_v (Rt.con "InvalidRegex" [ Text m ]))
  | Regex_matches_is -> let r = re a.(0) in bool (r.whole (txt a.(1)))
  | Regex_find -> let r = re a.(0) in Rt.maybe_text (Rx.find r (txt a.(1)))
  | Regex_find_all -> let r = re a.(0) in Rt.texts (Rx.find_all r (txt a.(1)))
  | Regex_groups -> (
    let r = re a.(0) in
    match Rx.groups r (txt a.(1)) with
    | None -> !Rt.none
    | Some l -> Rt.some_v (Rt.list (List.map Rt.maybe_text l)))
  | Regex_named_groups -> (
    let r = re a.(0) in
    match Rx.named_groups r (txt a.(1)) with None -> !Rt.none | Some l -> named_groups l)
  | Regex_replace -> let r = re a.(0) in let s = txt a.(1) in Text (Rx.replace r s (txt a.(2)))
  | Regex_split -> let r = re a.(0) in Rt.texts (Rx.split r (txt a.(1)))
  | _ -> call_io op a

(* the actions: called when the computation is run *)
and call_io op a =
  match op with
  | Io_print -> !Rt.out (txt a.(0)); !Rt.unit
  | Io_println -> !Rt.out (txt a.(0) ^ "\n"); !Rt.unit
  | Io_eprint -> !Rt.err (txt a.(0)); !Rt.unit
  | Io_eprintln -> !Rt.err (txt a.(0) ^ "\n"); !Rt.unit
  | Io_read_line -> Rt.maybe_text (Option.map (fun l -> chomp (Cp.decode_lossy l)) (!Rt.read_line ()))
  | Io_read_all -> text (Cp.decode_lossy (!Rt.read_all ()))
  | Io_read_all_bytes -> Bytes (!Rt.read_all ())
  | Io_args -> Rt.texts !Rt.args
  | Entry_failed -> raise (Rt.Entry_failed (txt a.(0)))
  | Io_exit ->
    (* values outside 0..255 (and non-integers) give 1 *)
    raise (Rt.Exit_code (match force a.(0) with Int c when c >= 0 && c <= 255 -> c | _ -> 1))
  | Http_send -> http_send (fields a.(0))
  | Io_sleep -> !Platform.sleep_ms (Float.max 0. (Big.to_float (int a.(0)))); !Rt.unit
  | Io_now -> Num.of_int64 (Int64.of_float (Float.floor (!Platform.now_ms ())))
  | Io_monotonic -> Num.make (Big.of_int64 (!Platform.monotonic_ns ())) (Big.of_int 1000000)
  | Io_utc_offset -> Int (!Platform.utc_offset_minutes ())
  | Io_seed -> random_seed ()
  | Io_env -> Rt.maybe_text (Platform.getenv (txt a.(0)))
  | Io_exists_is -> bool (Platform.exists (txt a.(0)))
  | Io_file_is -> bool (Platform.is_file (txt a.(0)))
  | Io_dir_is -> bool (Platform.is_dir (txt a.(0)))
  | Io_current_dir -> text (Cp.decode_lossy (Platform.current_dir ()))
  | Test_run_io -> run_io a.(0) a.(1)
  | _ -> call_file op (txt a.(0)) a

and call_file op path a =
  match op with
  | Io_read_file -> (
    match Platform.read_file path with
    | Ok b when Platform.valid b -> Rt.ok (text b)
    | Ok _ -> Rt.err_v (Rt.io_error (path ^ ": not valid UTF-8"))
    | Error e -> Rt.err_v (sys_err path e))
  | Io_read_bytes -> result path (Platform.read_file path) (fun b -> Bytes b)
  | Io_write_bytes -> result path (Platform.write_file path (byt a.(1))) unit_
  | Io_write_file -> result path (Platform.write_file path (txt a.(1))) unit_
  | Io_run -> program path a
  | Io_list_dir -> result path (Platform.list_dir path) Rt.texts
  | Io_remove_file -> result path (Platform.remove_file path) unit_
  | Io_make_dir -> result path (Platform.make_dir path) unit_
  | Io_glob -> glob path
  | Io_real_path -> result path (Platform.real_path_of path) text
  | _ -> Diag.internal "a built-in without code"

(* the value of a built-in by the name the prelude uses *)
let value name =
  match Prim_sigs.entry name with
  | Some (_, arity, op) ->
    if Prim_sigs.is_io_action name then begin
      let act = Act (action_of name op) in
      if arity = 0 then call act Rt.no_args
      else Prim ({ name; parity = arity; strict_args = 0; op = act }, Rt.no_args)
    end
    else if arity = 0 then call op Rt.no_args
    else Prim ({ name; parity = arity; strict_args = Prim_sigs.strict_bits name arity; op }, Rt.no_args)
  | None -> (
    match dynamic name with
    | Some p -> Prim (p, Rt.no_args)
    | None -> ( match Extern.find name with x -> Extern.value name x | exception Not_found -> Diag.internal ("no built-in " ^ name)))
