(* Dates and times: UNIX milliseconds (Num) and the fields of `Time.DateTime`, in the proleptic Gregorian calendar
   without leap seconds. Days are counted with big integers, so any year works. *)
exception Bad of string

let bad m = raise (Bad m)
let b = Big.of_int
let ms_per_day = b 86400000
let ms_per_minute = b 60000
let small x = Option.get (Big.to_int_opt x)

type fields = { year : Big.t; month : int; day : int; hour : int; minute : int; second : int; ms : int }

let leap y =
  let divisible k = Big.is_zero (Big.rem y (b k)) in
  divisible 4 && ((not (divisible 100)) || divisible 400)

let days_in_month y = function 2 -> if leap y then 29 else 28 | 4 | 6 | 9 | 11 -> 30 | _ -> 31

(* quotient and remainder toward negative infinity *)
let floor_div x k =
  let q = Num.fdiv x k in
  (q, Big.sub x (Big.mul q k))

(* days from 1970-01-01 (H. Hinnant's days_from_civil); m in 1..12, d any *)
let days_from_civil y m d =
  let y = if m <= 2 then Big.sub y Big.one else y in
  let era, yoe = floor_div y (b 400) in
  let yoe = small yoe in
  let doy = ((153 * if m > 2 then m - 3 else m + 9) + 2) / 5 in
  let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
  Big.add (Big.add (Big.mul era (b 146097)) (b (doe - 719468 - 1))) d

let civil_from_days z =
  let era, doe = floor_div (Big.add z (b 719468)) (b 146097) in
  let doe = small doe in
  let yoe = (doe - (doe / 1460) + (doe / 36524) - (doe / 146096)) / 365 in
  let doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100)) in
  let mp = ((5 * doy) + 2) / 153 in
  let d = doy - (((153 * mp) + 2) / 5) + 1 in
  let m = if mp < 10 then mp + 3 else mp - 9 in
  let y = Big.add (b yoe) (Big.mul era (b 400)) in
  ((if m <= 2 then Big.add y Big.one else y), m, d)

let offset_minutes off = Num.floor_b off

let of_ms off ms =
  let local = Big.add (Num.floor_b ms) (Big.mul (offset_minutes off) ms_per_minute) in
  let days, t = floor_div local ms_per_day in
  let t = small t in
  let year, month, day = civil_from_days days in
  { year; month; day; hour = t / 3600000; minute = t / 60000 mod 60; second = t / 1000 mod 60; ms = t mod 1000 }

let whole name v =
  if not (Num.is_int v) then bad (Printf.sprintf "the %s %s is not a whole number" name (Num.show v));
  Num.floor_b v

let field name v lo hi =
  match Big.to_int_opt (whole name v) with
  | Some x when x >= lo && x <= hi -> x
  | _ -> bad (Printf.sprintf "the %s %s is out of range" name (Num.show v))

let year_text y =
  if Big.signum y >= 0 && Big.compare y (b 9999) <= 0 then Printf.sprintf "%04d" (small y)
  else
    let s = Big.show (Big.abs y) in
    (if Big.signum y < 0 then "-" else "+") ^ String.make (max 0 (6 - String.length s)) '0' ^ s

(* checks the fields *)
let fields year month day hour minute second ms =
  let y = whole "year" year in
  let m = field "month" month 1 12 in
  let dim = days_in_month y m in
  let d =
    match Big.to_int_opt (whole "day" day) with
    | Some d when d >= 1 && d <= dim -> d
    | _ -> bad (Printf.sprintf "the day %s is not in %s-%02d, which has %d days" (Num.show day) (year_text y) m dim)
  in
  let hour = field "hour" hour 0 23 in
  let minute = field "minute" minute 0 59 in
  let second = field "second" second 0 59 in
  { year = y; month = m; day = d; hour; minute; second; ms = field "ms" ms 0 999 }

let to_ms off f =
  let days = days_from_civil f.year f.month (b f.day) in
  let in_day = ((((f.hour * 60) + f.minute) * 60) + f.second) * 1000 + f.ms in
  Num.of_big (Big.sub (Big.add (Big.mul days ms_per_day) (b in_day)) (Big.mul (offset_minutes off) ms_per_minute))

(* 1 (Monday) to 7 (Sunday). A month or a day out of range is carried *)
let weekday year month day =
  let carry, m = floor_div (Big.sub (Num.floor_b month) Big.one) (b 12) in
  let days = days_from_civil (Big.add (Num.floor_b year) carry) (small m + 1) (Num.floor_b day) in
  small (snd (floor_div (Big.add days (b 3)) (b 7))) + 1

let write_iso off ms =
  let f = of_ms off ms in
  let o = offset_minutes off in
  let zone =
    if Big.is_zero o then "Z"
    else
      let h, m = Big.quot_rem (Big.abs o) (b 60) in
      let hs = Big.show h in
      Printf.sprintf "%c%s%s:%02d" (if Big.signum o < 0 then '-' else '+') (if String.length hs < 2 then "0" else "") hs
        (small m)
  in
  Printf.sprintf "%s-%02d-%02dT%02d:%02d:%02d.%03d%s" (year_text f.year) f.month f.day f.hour f.minute f.second f.ms
    zone

(* YYYY-MM-DD, or with Thh:mm:ss, a fraction of 1 to 9 digits and Z or +-hh:mm *)
let parse_iso s =
  let syntax () =
    bad (Text_fns.quote s ^ " is not a date (YYYY-MM-DD) or a date and time (YYYY-MM-DDThh:mm:ss) of ISO 8601")
  in
  let n = String.length s in
  let i = ref 0 in
  let digits k =
    if !i + k > n || not (Lexer.string_forall Numlit.is_dec (String.sub s !i k)) then syntax ();
    let v = int_of_string ("0u" ^ String.sub s !i k) in
    i := !i + k;
    v
  in
  let ch c = if !i < n && s.[!i] = c then incr i else syntax () in
  let y = digits 4 in ch '-';
  let mo = digits 2 in ch '-';
  let d = digits 2 in
  let h = ref 0 and mi = ref 0 and se = ref 0 and ms = ref 0 and off = ref 0 in
  if !i < n then begin
    ch 'T'; h := digits 2; ch ':'; mi := digits 2; ch ':'; se := digits 2;
    if !i < n && s.[!i] = '.' then begin
      incr i;
      let start = !i in
      while !i < n && Numlit.is_dec s.[!i] do incr i done;
      let frac = String.sub s start (!i - start) in
      if frac = "" || String.length frac > 9 then syntax ();
      ms := int_of_string ("0u" ^ String.sub (frac ^ "00") 0 3)
    end;
    if !i < n then begin
      match s.[!i] with
      | 'Z' -> incr i
      | ('+' | '-') as c ->
        incr i;
        let oh = digits 2 in ch ':';
        let om = digits 2 in
        if oh > 23 || om > 59 then bad ("the offset " ^ String.sub s (!i - 6) 6 ^ " is out of range");
        off := ((oh * 60) + om) * if c = '-' then -1 else 1
      | _ -> syntax ()
    end;
    if !i < n then syntax ()
  end;
  let v x = Value.Int x in
  to_ms (v !off) (fields (v y) (v mo) (v d) (v !h) (v !mi) (v !se) (v !ms))
