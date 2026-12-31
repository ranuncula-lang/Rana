(* Code point helpers. Texts are UTF-8 strings; sources are read as arrays of code points. *)

let add b c = Buffer.add_utf_8_uchar b (Uchar.unsafe_of_int c)

(* s is valid UTF-8 *)
let array (s : string) : int array =
  let n = String.length s in
  let cnt = ref 0 in
  for i = 0 to n - 1 do
    if Char.code (String.unsafe_get s i) land 0xc0 <> 0x80 then incr cnt
  done;
  let out = Array.make !cnt 0 in
  let i = ref 0 and k = ref 0 in
  while !i < n do
    let d = String.get_utf_8_uchar s !i in
    out.(!k) <- Uchar.to_int (Uchar.utf_decode_uchar d);
    incr k;
    i := !i + Uchar.utf_decode_length d
  done;
  out

let iter f (s : string) =
  let n = String.length s in
  let i = ref 0 in
  while !i < n do
    let d = String.get_utf_8_uchar s !i in
    f (Uchar.to_int (Uchar.utf_decode_uchar d));
    i := !i + Uchar.utf_decode_length d
  done

let length s =
  let c = ref 0 in
  String.iter (fun ch -> if Char.code ch land 0xc0 <> 0x80 then incr c) s;
  !c

let slice (cps : int array) a b =
  let buf = Buffer.create (b - a + 8) in
  for i = a to b - 1 do add buf cps.(i) done;
  Buffer.contents buf

let str c = let b = Buffer.create 4 in add b c; Buffer.contents b

(* Error: the offset of the first byte that is not part of valid UTF-8 *)
let check_utf8 (s : string) : (unit, int) result =
  let n = String.length s in
  let rec go i =
    if i >= n then Ok ()
    else
      let d = String.get_utf_8_uchar s i in
      if Uchar.utf_decode_is_valid d then go (i + Uchar.utf_decode_length d) else Error i
  in
  go 0

(* each maximal invalid subpart becomes U+FFFD *)
let decode_lossy (s : string) : string =
  match check_utf8 s with
  | Ok () -> s
  | Error _ ->
    let n = String.length s in
    let b = Buffer.create n in
    let i = ref 0 in
    while !i < n do
      let d = String.get_utf_8_uchar s !i in
      Buffer.add_utf_8_uchar b (Uchar.utf_decode_uchar d);
      i := !i + Uchar.utf_decode_length d
    done;
    Buffer.contents b
