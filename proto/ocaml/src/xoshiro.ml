(* xoshiro256** and SplitMix64 (reference "Random numbers"); a Seed is four 64-bit values. *)
let ( ^^ ) = Int64.logxor
let shl = Int64.shift_left
let shr = Int64.shift_right_logical
let rotl x k = Int64.logor (shl x k) (shr x (64 - k))

let seed_of low64 =
  let x = ref low64 in
  let next () =
    x := Int64.add !x 0x9e3779b97f4a7c15L;
    let z = Int64.mul (!x ^^ shr !x 30) 0xbf58476d1ce4e5b9L in
    let z = Int64.mul (z ^^ shr z 27) 0x94d049bb133111ebL in
    z ^^ shr z 31
  in
  let a = next () in
  let b = next () in
  let c = next () in
  let d = next () in
  [| a; b; c; d |]

let next s0 =
  let s = Array.copy s0 in
  let result = Int64.mul (rotl (Int64.mul s.(1) 5L) 7) 9L in
  let t = shl s.(1) 17 in
  s.(2) <- s.(2) ^^ s.(0);
  s.(3) <- s.(3) ^^ s.(1);
  s.(1) <- s.(1) ^^ s.(2);
  s.(0) <- s.(0) ^^ s.(3);
  s.(2) <- s.(2) ^^ t;
  s.(3) <- rotl s.(3) 45;
  (result, s)

let float s =
  let v, s = next s in
  (Int64.to_float (shr v 11) /. 9007199254740992.0, s)

(* from 32 bytes *)
let of_bytes b = Array.init 4 (fun i -> String.get_int64_le b (8 * i))
