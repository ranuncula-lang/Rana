(* Num: exact rationals. An integer that fits in an int (except min_int) is Value.Int; every other value is a
   reduced ratio of two big integers. Nothing here depends on the width of int. *)
open Value

let of_big b =
  match Big.to_int_opt b with Some v when v <> min_int -> Int v | _ -> Rat (b, Big.one)

(* d <> 0 *)
let make n d =
  let n, d = if Big.signum d < 0 then (Big.neg n, Big.neg d) else (n, d) in
  let g = Big.gcd n d in
  let n, d = if Big.is_one g then (n, d) else (Big.quot n g, Big.quot d g) in
  if Big.is_one d then of_big n else Rat (n, d)

let num = function Int v -> Big.of_int v | Rat (n, _) -> n | _ -> assert false
let den = function Int _ -> Big.one | Rat (_, d) -> d | _ -> assert false
let zero = Int 0
let one = Int 1
let of_int v = if v = min_int then of_big (Big.of_int v) else Int v
let of_int64 v = of_big (Big.of_int64 v)

let add a b =
  match (a, b) with
  | Int x, Int y ->
    let r = x + y in
    if (x lxor r) land (y lxor r) < 0 || r = min_int then of_big (Big.add (Big.of_int x) (Big.of_int y)) else Int r
  | _ ->
    let da = den a and db = den b in
    if Big.is_one da && Big.is_one db then of_big (Big.add (num a) (num b))
    else make (Big.add (Big.mul (num a) db) (Big.mul (num b) da)) (Big.mul da db)

let neg = function Int x -> Int (-x) | a -> Rat (Big.neg (num a), den a)
let sub a b = add a (neg b)
let half_range = 1 lsl ((Sys.int_size - 1) / 2)

let mul a b =
  match (a, b) with
  | Int x, Int y ->
    if x < half_range && x > -half_range && y < half_range && y > -half_range then Int (x * y)
    else begin
      let lo = x * y in
      if x = 0 || (lo / x = y && lo <> min_int) then Int lo else of_big (Big.mul (Big.of_int x) (Big.of_int y))
    end
  | _ ->
    let da = den a and db = den b in
    if Big.is_one da && Big.is_one db then of_big (Big.mul (num a) (num b))
    else make (Big.mul (num a) (num b)) (Big.mul da db)

let is_zero = function Int 0 -> true | _ -> false

(* exact division; division by 0 gives 0 *)
let div a b =
  if is_zero b then zero
  else
    match (a, b) with
    | Int x, Int y when x mod y = 0 -> Int (x / y)
    | _ -> make (Big.mul (num a) (den b)) (Big.mul (den a) (num b))

let compare a b =
  match (a, b) with
  | Int x, Int y -> Int.compare x y
  | _ -> Big.compare (Big.mul (num a) (den b)) (Big.mul (num b) (den a))

let equal a b =
  match (a, b) with
  | Int x, Int y -> x = y
  | Rat (n, d), Rat (n2, d2) -> Big.equal n n2 && Big.equal d d2
  | _ -> false

let is_int = function Int _ -> true | a -> Big.is_one (den a)
let sign = function Int x -> Int.compare x 0 | a -> Big.signum (num a)
let abs a = if sign a < 0 then neg a else a

(* twos, fives and the rest of a positive d *)
let factor25 d =
  let twos = Big.lowest_set_bit d in
  let d = if twos > 0 then Big.shift_right d twos else d in
  let divides p d = Big.is_zero (Big.rem d p) in
  (* larger and larger powers of 5 first, so that a large power is also fast *)
  let rec up p e d fives pows =
    if divides p d then up (Big.mul p p) (2 * e) (Big.quot d p) (fives + e) ((e, p) :: pows) else (d, fives, pows)
  in
  let d, fives, pows = up (Big.of_int 5) 1 d 0 [] in
  let d, fives =
    List.fold_left (fun (d, f) (e, p) -> if divides p d then (Big.quot d p, f + e) else (d, f)) (d, fives) pows
  in
  (twos, fives, d)

let insert_point digits k =
  let n = String.length digits in
  let p = if n <= k then String.make (k - n + 1) '0' ^ digits else digits in
  let n = String.length p in
  (String.sub p 0 (n - k), String.sub p (n - k) k)

(* the inspect form: integers, finite decimals (0.25), otherwise n/d *)
let show = function
  | Int v -> string_of_int v
  | a ->
    let n = num a and d = den a in
    if Big.is_one d then Big.show n
    else begin
      let twos, fives, rest = factor25 d in
      if not (Big.is_one rest) then Big.show n ^ "/" ^ Big.show d
      else begin
        let k = max twos fives in
        let scaled =
          if twos >= fives then Big.mul n (Big.pow (Big.of_int 5) (twos - fives)) else Big.shift_left n (fives - twos)
        in
        let i, f = insert_point (Big.show (Big.abs scaled)) k in
        (if Big.signum scaled < 0 then "-" else "") ^ i ^ "." ^ f
      end
    end

let fdiv a b =
  let q, r = Big.quot_rem a b in
  if (not (Big.is_zero r)) && Big.signum r <> Big.signum b then Big.sub q Big.one else q

let floor_b a = fdiv (num a) (den a)
let ceil_b a = Big.neg (fdiv (Big.neg (num a)) (den a))
let floor a = if is_int a then a else of_big (floor_b a)
let ceil a = if is_int a then a else of_big (ceil_b a)
let half = Rat (Big.one, Big.two)
let big_even b = Big.is_zero (Big.rem b Big.two)

let round_b a ~even =
  if is_int a then num a
  else begin
    let f = floor_b a in
    let c = compare (sub a (of_big f)) half in
    if c < 0 then f
    else if c > 0 then Big.add f Big.one
    else if even then (if big_even f then f else Big.add f Big.one)
    else if sign a > 0 then Big.add f Big.one
    else f
  end

let round a ~even = of_big (round_b a ~even)
let trunc_b a = match a with Int v -> Big.of_int v | _ -> Big.quot (num a) (den a)
let trunc a = match a with Int _ -> a | _ -> of_big (trunc_b a)

(* Euclidean division (b <> 0): q an integer, 0 <= r < |b| *)
let ediv a b =
  match (a, b) with
  | Int x, Int y ->
    let q = x / y and r = x mod y in
    if r >= 0 then (of_int q, Int r) else if y > 0 then (of_int (q - 1), Int (r + y)) else (of_int (q + 1), Int (r - y))
  | _ ->
    let q = of_big (Big.mul (Big.of_int (sign b)) (floor_b (div a (abs b)))) in
    (q, sub a (mul b q))

(* the nearest Float (ties to even); infinity when out of range *)
let to_float q =
  if is_int q then Big.to_float (num q)
  else begin
    let neg_ = sign q < 0 in
    let a = Big.abs (num q) and b = den q in
    let min_normal = make Big.one (Big.shift_left Big.one 1022) in
    let f =
      if compare (abs q) min_normal < 0 then
        ldexp (Big.to_float (round_b (mul (abs q) (of_big (Big.shift_left Big.one 1074))) ~even:true)) (-1074)
      else begin
        let shift = 64 - (Big.bit_length a - Big.bit_length b) in
        let a2, b2 = if shift >= 0 then (Big.shift_left a shift, b) else (a, Big.shift_left b (-shift)) in
        let quo, rem = Big.quot_rem a2 b2 in
        let quo = Big.shift_left quo 1 in
        let quo = if Big.is_zero rem then quo else Big.add quo Big.one in
        ldexp (Big.to_float quo) (-shift - 1)
      end
    in
    if neg_ then -.f else f
  end

(* the exact value of a finite Float; nan and infinity give 0 *)
let of_float f =
  if Float.is_nan f || Float.abs f = infinity || f = 0.0 then zero
  else begin
    let m, e = Float.frexp f in
    let mb = Big.of_int64 (Int64.of_float (ldexp m 53)) in
    let sh = e - 53 in
    if sh >= 0 then of_big (Big.shift_left mb sh) else make mb (Big.shift_left Big.one (-sh))
  end

(* n fractional digits (ties to even; no - for 0) *)
let to_fixed n q =
  let scaled = round_b (mul q (of_big (Big.pow10 n))) ~even:true in
  let i, f = insert_point (Big.show (Big.abs scaled)) n in
  (if Big.signum scaled < 0 then "-" else "") ^ i ^ if n > 0 then "." ^ f else ""

(* b to an integer power: negative gives the reciprocal; 0 to a negative power is 0 *)
let pow b e ~too_big =
  if Big.is_zero e then one
  else if is_zero b then zero
  else if equal b one then one
  else if equal b (Int (-1)) then (if big_even e then one else b)
  else begin
    let ae = Big.abs e in
    if Big.bit_length ae > 30 then too_big ();
    let k = match Big.to_int_opt ae with Some k -> k | None -> too_big (); 0 in
    let bits = float_of_int (Big.bit_length (num b) + Big.bit_length (den b)) *. float_of_int k in
    if bits > 2147483648.0 then too_big ();
    let n = Big.pow (num b) k and d = Big.pow (den b) k in
    (* powers of a reduced fraction are reduced *)
    let r = if Big.is_one d then of_big n else Rat (n, d) in
    if Big.signum e > 0 then r else div one r
  end
