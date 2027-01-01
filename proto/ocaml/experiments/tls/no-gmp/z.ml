(* The part of zarith that mirage-crypto-pk uses, in plain OCaml on rana's own big integers, so that ocaml-tls needs no
   GMP. It is NOT constant-time: powm_sec must not see a secret. A client that offers only ECDHE key exchange and has no
   certificate of its own uses RSA to verify signatures alone, where everything is public. *)
module Big = Rana_big

(* the limbs are kept from the highest to the lowest: callers compare numbers that are not negative with the
   polymorphic compare, which looks at the length of an array and then at its elements from the first *)
type t = { sg : int; limbs : int array }

let rev a = let n = Array.length a in Array.init n (fun i -> a.(n - 1 - i))
let big a : Big.t = { sg = a.sg; m = rev a.limbs }
let z (b : Big.t) = { sg = b.sg; limbs = rev b.m }
let compare a b = Big.compare (big a) (big b)
let ( = ) a b = Int.equal (compare a b) 0
let ( < ) a b = Int.compare (compare a b) 0 < 0
let ( > ) a b = b < a
let ( <= ) a b = not (b < a)
let ( >= ) a b = not (a < b)
let ( <> ) a b = not (a = b)
let zero = z Big.zero
let one = z Big.one
let of_int i = z (Big.of_int i)
let ( ~$ ) = of_int
let of_int64 i = z (Big.of_int64 i)
let of_int64_unsigned i =
  let b = Big.of_int64 i in
  z (if Big.signum b |> Int.equal (-1) then Big.add b (Big.shift_left Big.one 64) else b)
let of_int32_unsigned i = of_int64 (Int64.logand (Int64.of_int32 i) 0xffffffffL)
let to_int a = match Big.to_int_opt (big a) with Some i -> i | None -> raise (Failure "Z.to_int")
let to_int64_unsigned a = Big.to_int64_wrap (big a)
let to_int32_unsigned a = Int64.to_int32 (to_int64_unsigned a)
let op f a b = z (f (big a) (big b))
let ( + ) = op Big.add
let ( - ) = op Big.sub
let ( * ) = op Big.mul
let ( / ) = op Big.quot
let div = ( / )
let rem = op Big.rem
let ( mod ) = rem
let div_rem a b = let q, r = Big.quot_rem (big a) (big b) in (z q, z r)
let abs a = z (Big.abs (big a))
let erem a b = let r = rem a b in if r < zero then r + abs b else r
let gcd = op Big.gcd
let lcm a b = abs (a * b) / gcd a b
let pred a = a - one
let succ a = a + one
let numbits a = Big.bit_length (big a)
let size a = Int.max 1 (Stdlib.( / ) (Stdlib.( + ) (numbits a) 63) 64)
let is_odd a = Big.lowest_set_bit (big a) |> Int.equal 0
let ( lsl ) a k = z (Big.shift_left (big a) k)
(* of numbers that are not negative *)
let ( asr ) a k = z (Big.shift_right (big a) k)
let ( land ) a b =
  let x = (big a).m and y = (big b).m in
  z (Big.mk 1 (Array.init (Int.min (Array.length x) (Array.length y)) (fun i -> Int.logand x.(i) y.(i))))

let powm b e n =
  let n = big n and m = (big e).m in
  let mul x y = Big.rem (Big.mul x y) n in
  let b = Big.rem (big b) n and r = ref (Big.rem Big.one n) in
  for i = Stdlib.pred (Array.length m) downto 0 do
    for j = Stdlib.pred Big.lb downto 0 do
      r := mul !r !r;
      if Int.equal (Int.logand (Int.shift_right m.(i) j) 1) 1 then r := mul !r b
    done
  done;
  z !r

let powm_sec = powm

let invert a n =
  let rec go r0 s0 r1 s1 = if r1 = zero then (r0, s0) else let q = r0 / r1 in go r1 s1 (r0 - (q * r1)) (s0 - (q * s1)) in
  let g, s = go (erem a n) one n zero in
  if g = one then erem s n else raise Division_by_zero

let small_primes = [ 2; 3; 5; 7; 11; 13; 17; 19; 23; 29; 31; 37; 41; 43; 47; 53; 59; 61; 67; 71; 73; 79; 83; 89; 97; 101; 103 ]

(* Miller-Rabin with the first [rounds] primes *)
let probab_prime n rounds =
  if n <= of_int 103 then if List.exists (fun p -> n = of_int p) small_primes then 2 else 0
  else if not (is_odd n) then 0
  else begin
    let m = pred n in
    let s = Big.lowest_set_bit (big m) in
    let d = m asr s in
    let witness a =
      let rec squares x i = not (x = m) && (Int.equal i 1 || squares (x * x mod n) (Stdlib.pred i)) in
      let x = powm (of_int a) d n in
      not (x = one) && squares x s
    in
    if List.exists witness (List.filteri (fun i _ -> Int.compare i rounds |> Int.equal (-1)) small_primes) then 0 else 1
  end

let rec nextprime n = let n = succ n in if Int.equal (probab_prime n 25) 0 then nextprime n else n
let to_string a = Big.show (big a)
let pp_print f a = Format.pp_print_string f (to_string a)
