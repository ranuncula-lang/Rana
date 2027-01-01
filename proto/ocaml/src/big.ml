(* Big integers in plain OCaml, so that the native and the WASI builds share one implementation (zarith needs GMP or
   a JavaScript host). Limbs have 30 bits where int has 63 bits and 15 bits where int has 31 bits (wasm_of_ocaml):
   in both, (B-1)^2 + 2(B-1) fits in an int. *)

type t = { sg : int; m : int array } (* little endian, no zero limb at the top; sg = 0 only for zero *)

let lb = if Sys.int_size > 32 then 30 else 15
let base = 1 lsl lb
let mask = base - 1
let zero = { sg = 0; m = [||] }

let norm_len a =
  let n = ref (Array.length a) in
  while !n > 0 && a.(!n - 1) = 0 do decr n done;
  !n

let trim a = let n = norm_len a in if n = Array.length a then a else Array.sub a 0 n
let mk sg a = let a = trim a in if Array.length a = 0 then zero else { sg; m = a }

let of_int v =
  if v = 0 then zero
  else begin
    (* works on the negative side so that min_int is not a special case *)
    let neg = v < 0 in
    let v = if neg then v else -v in
    let rec go v acc = if v = 0 then List.rev acc else go (v / base) (-(v mod base) :: acc) in
    { sg = (if neg then -1 else 1); m = Array.of_list (go v []) }
  end

let one = of_int 1
let two = of_int 2
let is_zero a = a.sg = 0
let is_one a = a.sg = 1 && Array.length a.m = 1 && a.m.(0) = 1
let signum a = a.sg
let neg a = { a with sg = -a.sg }
let abs a = if a.sg < 0 then neg a else a

let cmp_mag a b =
  let la = Array.length a and lb = Array.length b in
  if la <> lb then compare la lb
  else begin
    let i = ref (la - 1) in
    while !i >= 0 && a.(!i) = b.(!i) do decr i done;
    if !i < 0 then 0 else compare a.(!i) b.(!i)
  end

let compare a b =
  if a.sg <> b.sg then Int.compare a.sg b.sg else if a.sg >= 0 then cmp_mag a.m b.m else cmp_mag b.m a.m

let equal a b = compare a b = 0

let bits_of v = let rec go v n = if v = 0 then n else go (v lsr 1) (n + 1) in go v 0
let bit_length_mag m = let n = Array.length m in if n = 0 then 0 else ((n - 1) * lb) + bits_of m.(n - 1)
let bit_length a = bit_length_mag a.m

(* the int, when the magnitude is at most max_int *)
let to_int_opt a =
  if a.sg = 0 then Some 0
  else if bit_length a > Sys.int_size - 1 then None
  else begin
    let v = ref 0 in
    for i = Array.length a.m - 1 downto 0 do v := (!v lsl lb) lor a.m.(i) done;
    Some (if a.sg < 0 then - !v else !v)
  end

let add_mag a b =
  let a, b = if Array.length a >= Array.length b then (a, b) else (b, a) in
  let la = Array.length a and l2 = Array.length b in
  let r = Array.make (la + 1) 0 in
  let c = ref 0 in
  for i = 0 to la - 1 do
    let s = a.(i) + (if i < l2 then b.(i) else 0) + !c in
    r.(i) <- s land mask;
    c := s lsr lb
  done;
  r.(la) <- !c;
  trim r

(* a >= b *)
let sub_mag a b =
  let la = Array.length a and l2 = Array.length b in
  let r = Array.make la 0 in
  let c = ref 0 in
  for i = 0 to la - 1 do
    let s = a.(i) - (if i < l2 then b.(i) else 0) - !c in
    if s < 0 then (r.(i) <- s + base; c := 1) else (r.(i) <- s; c := 0)
  done;
  trim r

let add a b =
  if a.sg = 0 then b
  else if b.sg = 0 then a
  else if a.sg = b.sg then { sg = a.sg; m = add_mag a.m b.m }
  else
    match cmp_mag a.m b.m with
    | 0 -> zero
    | c when c > 0 -> { sg = a.sg; m = sub_mag a.m b.m }
    | _ -> { sg = b.sg; m = sub_mag b.m a.m }

let sub a b = add a (neg b)

let school a b =
  let la = Array.length a and l2 = Array.length b in
  let r = Array.make (la + l2) 0 in
  for i = 0 to la - 1 do
    let x = Array.unsafe_get a i in
    if x <> 0 then begin
      let c = ref 0 in
      for j = 0 to l2 - 1 do
        let t = Array.unsafe_get r (i + j) + (x * Array.unsafe_get b j) + !c in
        Array.unsafe_set r (i + j) (t land mask);
        c := t lsr lb
      done;
      r.(i + l2) <- !c
    end
  done;
  trim r

let shift_limbs a k = if Array.length a = 0 then a else Array.append (Array.make k 0) a

(* Karatsuba above 40 limbs *)
let rec mul_mag a b =
  let la = Array.length a and l2 = Array.length b in
  if la = 0 || l2 = 0 then [||]
  else if min la l2 < 40 then school a b
  else begin
    let h = (max la l2 + 1) / 2 in
    let lo x = trim (Array.sub x 0 (min h (Array.length x))) in
    let hi x = if Array.length x <= h then [||] else Array.sub x h (Array.length x - h) in
    let a0 = lo a and a1 = hi a and b0 = lo b and b1 = hi b in
    let z0 = mul_mag a0 b0 and z2 = mul_mag a1 b1 in
    let z1 = sub_mag (sub_mag (mul_mag (add_mag a0 a1) (add_mag b0 b1)) z0) z2 in
    add_mag (add_mag z0 (shift_limbs z1 h)) (shift_limbs z2 (2 * h))
  end

let mul a b = if a.sg = 0 || b.sg = 0 then zero else { sg = a.sg * b.sg; m = mul_mag a.m b.m }

let shl_mag a k =
  if Array.length a = 0 then a
  else begin
    let q = k / lb and r = k mod lb in
    let n = Array.length a in
    let out = Array.make (n + q + 1) 0 in
    let c = ref 0 in
    for i = 0 to n - 1 do
      let v = (a.(i) lsl r) lor !c in
      out.(i + q) <- v land mask;
      c := v lsr lb
    done;
    out.(n + q) <- !c;
    trim out
  end

let shr_mag a k =
  let q = k / lb and r = k mod lb in
  let n = Array.length a in
  if q >= n then [||]
  else begin
    let out = Array.make (n - q) 0 in
    for i = 0 to n - q - 1 do
      let hi = if i + q + 1 < n then a.(i + q + 1) else 0 in
      out.(i) <- (a.(i + q) lsr r) lor ((hi lsl (lb - r)) land mask)
    done;
    trim out
  end

let shift_left a k = if a.sg = 0 then a else { a with m = shl_mag a.m k }
(* of a non-negative number *)
let shift_right a k = mk a.sg (shr_mag a.m k)

(* by one limb *)
let divmod_small a d =
  let n = Array.length a in
  let q = Array.make n 0 in
  let r = ref 0 in
  for i = n - 1 downto 0 do
    let t = (!r lsl lb) lor a.(i) in
    q.(i) <- t / d;
    r := t mod d
  done;
  (trim q, !r)

(* Knuth's algorithm D *)
let divmod_mag a b =
  let n = Array.length b in
  if n = 0 then raise Division_by_zero
  else if cmp_mag a b < 0 then ([||], a)
  else if n = 1 then let q, r = divmod_small a b.(0) in (q, if r = 0 then [||] else [| r |])
  else begin
    let s = lb - bits_of b.(n - 1) in
    let v = shl_mag b s in
    let u0 = shl_mag a s in
    let m = Array.length a - n in
    let u = Array.make (Array.length a + 1) 0 in
    Array.blit u0 0 u 0 (Array.length u0);
    let q = Array.make (m + 1) 0 in
    let vt = v.(n - 1) and vs = v.(n - 2) in
    for j = m downto 0 do
      let num = (u.(j + n) lsl lb) lor u.(j + n - 1) in
      let qh = ref (num / vt) in
      let rh = ref (num - (!qh * vt)) in
      while !rh < base && (!qh >= base || !qh * vs > (!rh lsl lb) lor u.(j + n - 2)) do
        decr qh;
        rh := !rh + vt
      done;
      let c = ref 0 and bw = ref 0 in
      let qv = !qh in
      for i = 0 to n - 1 do
        let p = (qv * Array.unsafe_get v i) + !c in
        c := p lsr lb;
        let t = Array.unsafe_get u (i + j) - (p land mask) - !bw in
        if t < 0 then (Array.unsafe_set u (i + j) (t + base); bw := 1) else (Array.unsafe_set u (i + j) t; bw := 0)
      done;
      let t = u.(j + n) - !c - !bw in
      if t < 0 then begin
        u.(j + n) <- t + base;
        decr qh;
        let c = ref 0 in
        for i = 0 to n - 1 do
          let s = u.(i + j) + v.(i) + !c in
          u.(i + j) <- s land mask;
          c := s lsr lb
        done;
        u.(j + n) <- (u.(j + n) + !c) land mask
      end
      else u.(j + n) <- t;
      q.(j) <- !qh
    done;
    (trim q, shr_mag (trim u) s)
  end

(* truncated: the remainder has the sign of a *)
let quot_rem a b =
  let q, r = divmod_mag a.m b.m in
  (mk (a.sg * b.sg) q, mk a.sg r)

let quot a b = fst (quot_rem a b)
let rem a b = snd (quot_rem a b)

let gcd a b =
  let rec go a b = if Array.length b = 0 then a else go b (snd (divmod_mag a b)) in
  mk 1 (go a.m b.m)

let pow b e =
  let rec go acc b e =
    if e = 0 then acc else go (if e land 1 = 1 then mul acc b else acc) (if e > 1 then mul b b else b) (e lsr 1)
  in
  go one b e

let ten = of_int 10
let pow10 n = pow ten n

let lowest_set_bit a =
  if a.sg = 0 then -1
  else begin
    let i = ref 0 in
    while a.m.(!i) = 0 do incr i done;
    let v = ref a.m.(!i) and k = ref 0 in
    while !v land 1 = 0 do v := !v lsr 1; incr k done;
    (!i * lb) + !k
  end

(* decimal: chunks of dc digits, larger numbers split at powers of ten *)
let dc = if lb = 30 then 9 else 4
let dcv = if lb = 30 then 1000000000 else 10000

let show a =
  if a.sg = 0 then "0"
  else begin
    let small_digits m =
      let rec go m acc =
        if Array.length m = 0 then acc
        else let q, r = divmod_small m dcv in go q (r :: acc)
      in
      match go m [] with
      | [] -> "0"
      | x :: rest -> String.concat "" (string_of_int x :: List.map (fun r -> Printf.sprintf "%0*d" dc r) rest)
    in
    let pows = Hashtbl.create 8 in
    let p10 n =
      match Hashtbl.find_opt pows n with
      | Some p -> p
      | None -> let p = (pow10 n).m in Hashtbl.add pows n p; p
    in
    (* the digits of m, padded to w when pad *)
    let rec go m w pad =
      if Array.length m <= 60 then begin
        let s = small_digits m in
        if pad then String.make (w - String.length s) '0' ^ s else s
      end
      else begin
        let h = w / 2 in
        let q, r = divmod_mag m (p10 h) in
        if Array.length q = 0 then (if pad then String.make (w - h) '0' ^ go r h true else go r h false)
        else go q (w - h) pad ^ go r h true
      end
    in
    let w = int_of_float (float_of_int (bit_length a) *. 0.30103) + 2 in (* an int of 31 bits is too small for the product *)
    let s = go a.m w false in
    if a.sg < 0 then "-" ^ s else s
  end

(* decimal digits with an optional minus *)
let parse s =
  let neg_ = String.length s > 0 && s.[0] = '-' in
  let s = if neg_ then String.sub s 1 (String.length s - 1) else s in
  let rec go a b =
    if b - a <= dc then (if b <= a then zero else of_int (int_of_string ("0u" ^ String.sub s a (b - a))))
    else begin
      let k = (b - a) / 2 in
      add (mul (go a (b - k)) (pow10 k)) (go (b - k) b)
    end
  in
  let v = go 0 (String.length s) in
  if neg_ then neg v else v

(* the nearest double, ties to even *)
let to_float a =
  if a.sg = 0 then 0.0
  else begin
    let bl = bit_length a in
    let f =
      if bl <= 53 then Array.fold_right (fun x acc -> (acc *. float_of_int base) +. float_of_int x) a.m 0.0
      else if bl > 1024 then infinity
      else begin
        let sh = bl - 54 in
        let top = shr_mag a.m sh in
        let sticky = cmp_mag (shl_mag top sh) a.m <> 0 in
        (* 54 bits: 53 and the rounding bit *)
        let hi = shr_mag top 1 in
        let half = top.(0) land 1 = 1 in
        let odd = hi.(0) land 1 = 1 in
        let hi = if half && (sticky || odd) then add_mag hi [| 1 |] else hi in
        let v = Array.fold_right (fun x acc -> (acc *. float_of_int base) +. float_of_int x) hi 0.0 in
        ldexp v (sh + 1)
      end
    in
    if a.sg < 0 then -.f else f
  end

let of_int64 v =
  let rec go v acc = (* v <= 0 *)
    if v = 0L then List.rev acc
    else go (Int64.div v (Int64.of_int base)) (-(Int64.to_int (Int64.rem v (Int64.of_int base))) :: acc)
  in
  if v = 0L then zero
  else { sg = (if v < 0L then -1 else 1); m = Array.of_list (go (if v < 0L then v else Int64.neg v) []) }

(* the low 64 bits (two's complement) *)
let to_int64_wrap a =
  let v = ref 0L in
  let n = min (Array.length a.m) ((64 / lb) + 1) in
  for i = n - 1 downto 0 do v := Int64.logor (Int64.shift_left !v lb) (Int64.of_int a.m.(i)) done;
  if a.sg < 0 then Int64.neg !v else !v

let fits_int64 a = bit_length a <= 63

(* an exact integer value *)
let of_float f =
  if Float.abs f < 1e15 then of_int64 (Int64.of_float f)
  else begin
    let m, e = Float.frexp f in
    let mi = Int64.of_float (ldexp m 53) in
    let v = of_int64 mi in
    if e >= 53 then shift_left v (e - 53) else quot v (shift_left one (53 - e))
  end

(* the magnitude in bytes, the lowest first, without zeros at the top *)
let to_bytes_le a =
  let n = (bit_length a + 7) / 8 in
  String.init n (fun i ->
      let bit = 8 * i in
      let l = bit / lb and s = bit mod lb in
      let lo = a.m.(l) lsr s in
      let hi = if s + 8 > lb && l + 1 < Array.length a.m then a.m.(l + 1) lsl (lb - s) else 0 in
      Char.unsafe_chr ((lo lor hi) land 255))

let of_bytes_le s =
  let n = String.length s in
  let m = Array.make (((8 * n) / lb) + 1) 0 in
  String.iteri
    (fun i c ->
      let bit = 8 * i in
      let l = bit / lb and sh = bit mod lb in
      let v = Char.code c lsl sh in
      m.(l) <- m.(l) lor (v land mask);
      if v > mask then m.(l + 1) <- m.(l + 1) lor (v lsr lb))
    s;
  mk 1 m
