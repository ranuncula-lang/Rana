(* The text of a Float: the fewest digits that read back as the same value, in decimal form, or exponent form at
   1e21 and above or below 1e-7 (reference "inspect format"). *)

let digits_exp x =
  (* the shortest digits d1 d2 ... and the exponent of d1, for finite x > 0 *)
  let rec go p =
    let s = Printf.sprintf "%.*e" (p - 1) x in
    if p >= 17 || float_of_string s = x then s else go (p + 1)
  in
  let s = go 1 in
  let e = String.index s 'e' in
  let mant = String.sub s 0 e in
  let es = String.sub s (e + 1) (String.length s - e - 1) in
  let es = if es.[0] = '+' then String.sub es 1 (String.length es - 1) else es in
  let ds = String.concat "" (String.split_on_char '.' mant) in
  let n = ref (String.length ds) in
  while !n > 1 && ds.[!n - 1] = '0' do decr n done;
  (String.sub ds 0 !n, int_of_string es)

let rec repr x =
  if Float.is_nan x then "nan"
  else if x = infinity then "inf"
  else if x = neg_infinity then "-inf"
  else if Float.sign_bit x then "-" ^ repr (-.x)
  else if x = 0.0 then "0.0"
  else begin
    let digits, exp = digits_exp x in
    let n = String.length digits in
    if x >= 1e21 || x < 1e-7 then
      (if n = 1 then digits ^ ".0" else String.sub digits 0 1 ^ "." ^ String.sub digits 1 (n - 1))
      ^ "e" ^ string_of_int exp
    else if exp >= 0 then
      if n > exp + 1 then String.sub digits 0 (exp + 1) ^ "." ^ String.sub digits (exp + 1) (n - exp - 1)
      else digits ^ String.make (exp + 1 - n) '0' ^ ".0"
    else "0." ^ String.make (-exp - 1) '0' ^ digits
  end

(* the inspect form *)
let show x =
  if Float.is_nan x then "Float.nan"
  else if x = infinity then "Float.inf"
  else if x = neg_infinity then "(~ Float.inf)"
  else repr x ^ "f"
