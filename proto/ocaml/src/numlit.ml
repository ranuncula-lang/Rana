(* Forms of numeric literals (reference "Numeric literals"). Shared by the lexer and Text.to-num. *)
type result = N of Value.value | F of float | Bad | Zero_denominator | Too_big

let max_exponent = 10000
let is_dec c = c >= '0' && c <= '9'
let is_hex c = is_dec c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
let is_bin c = c = '0' || c = '1'

(* from i, digits with single `_` between them: the end and the digits *)
let group is_d s i =
  let n = String.length s in
  if i >= n || not (is_d s.[i]) then None
  else begin
    let b = Buffer.create 16 in
    let rec go j =
      if j < n && is_d s.[j] then (Buffer.add_char b s.[j]; go (j + 1))
      else if j + 1 < n && s.[j] = '_' && is_d s.[j + 1] then go (j + 1)
      else j
    in
    let j = go i in
    Some (j, Buffer.contents b)
  end

let digit c = if c <= '9' then Char.code c - 48 else (Char.code c lor 32) - 87

let of_base ds base =
  let bits = if base = 16 then 4 else 1 in
  let rec go lo hi =
    if hi - lo <= 6 then begin
      let v = ref 0 in
      for i = lo to hi - 1 do v := (!v * base) + digit ds.[i] done;
      Big.of_int !v
    end
    else
      let mid = (lo + hi) / 2 in
      Big.add (Big.shift_left (go lo mid) ((hi - mid) * bits)) (go mid hi)
  in
  go 0 (String.length ds)

let parse s =
  let n = String.length s in
  let neg = n > 0 && (s.[0] = '~' || s.[0] = '-') in
  let i = if neg then 1 else 0 in
  let sq q = N (if neg then Num.neg q else q) in
  let prefixed is_d base =
    match group is_d s (i + 2) with Some (j, ds) when j = n -> sq (Num.of_big (of_base ds base)) | _ -> Bad
  in
  if n >= i + 2 && s.[i] = '0' && s.[i + 1] = 'x' then prefixed is_hex 16
  else if n >= i + 2 && s.[i] = '0' && s.[i + 1] = 'b' then prefixed is_bin 2
  else
    match group is_dec s i with
    | None -> Bad
    | Some (j, ip) when j < n && s.[j] = '/' -> (
      match group is_dec s (j + 1) with
      | Some (k, den) when k = n ->
        let d = Big.parse den in
        if Big.is_zero d then Zero_denominator else sq (Num.make (Big.parse ip) d)
      | _ -> Bad)
    | Some (j, ip) -> (
      let frac =
        if j < n && s.[j] = '.' then match group is_dec s (j + 1) with Some (k, f) -> Some (k, Some f) | None -> None
        else Some (j, None)
      in
      match frac with
      | None -> Bad
      | Some (j, frac) -> (
        let exp =
          if j < n && s.[j] = 'e' then begin
            let k = if j + 1 < n && s.[j + 1] = '-' then j + 2 else j + 1 in
            match group is_dec s k with Some (m, e) -> Some (m, Some (k = j + 2, e)) | None -> None
          end
          else Some (j, None)
        in
        match exp with
        | None -> Bad
        | Some (j, exp) ->
          let is_float = j = n - 1 && s.[j] = 'f' in
          if j <> n && not is_float then Bad
          else if is_float then begin
            let txt =
              ip
              ^ (match frac with Some f -> "." ^ f | None -> "")
              ^ match exp with Some (m, e) -> "e" ^ (if m then "-" else "") ^ e | None -> ""
            in
            let f = float_of_string txt in
            F (if neg then -.f else f)
          end
          else begin
            let f = Option.value frac ~default:"" in
            let mant = Big.parse (ip ^ f) in
            if Big.is_zero mant then N Num.zero
            else begin
              let e =
                match exp with
                | None -> Some 0
                | Some (m, e) -> (
                  match Big.to_int_opt (Big.parse e) with
                  | Some v when v <= max_exponent -> Some (if m then -v else v)
                  | _ -> None)
              in
              match e with
              | None -> Too_big
              | Some e ->
                let e = e - String.length f in
                sq (if e >= 0 then Num.of_big (Big.mul mant (Big.pow10 e)) else Num.make mant (Big.pow10 (-e)))
            end
          end))
