(* Extended grapheme clusters (UAX #29, Unicode 18.0) from the tables in Unicode_data. *)
module U = Unicode_data

type gcb = Other | CR | LF | Control | Extend | ZWJ | RI | Prepend | Spacing_mark | L | V | T | LV | LVT

(* binary search in closed ranges sorted ascending *)
let in_ranges tbl cp =
  let tbl = Lazy.force tbl in
  let rec go lo hi =
    if lo > hi then false
    else
      let mid = (lo + hi) / 2 in
      if cp < tbl.(2 * mid) then go lo (mid - 1) else if cp > tbl.((2 * mid) + 1) then go (mid + 1) hi else true
  in
  go 0 ((Array.length tbl / 2) - 1)

let gcb_of cp =
  if cp < 0x7f then if cp = 0xd then CR else if cp = 0xa then LF else if cp < 0x20 then Control else Other
  else if in_ranges U.gcb_control cp then Control
  else if in_ranges U.gcb_extend cp then Extend
  else if in_ranges U.gcb_zwj cp then ZWJ
  else if in_ranges U.gcb_regional_indicator cp then RI
  else if in_ranges U.gcb_prepend cp then Prepend
  else if in_ranges U.gcb_spacingmark cp then Spacing_mark
  else if in_ranges U.gcb_l cp then L
  else if in_ranges U.gcb_v cp then V
  else if in_ranges U.gcb_t cp then T
  else if in_ranges U.gcb_lv cp then LV
  else if in_ranges U.gcb_lvt cp then LVT
  else Other

type incb = INone | IConsonant | IExtend | ILinker

let incb_of cp =
  if cp < 0x300 then INone
  else if in_ranges U.incb_consonant cp then IConsonant
  else if in_ranges U.incb_linker cp then ILinker
  else if in_ranges U.incb_extend cp then IExtend
  else INone

let is_ext_pict cp = cp >= 0xa9 && in_ranges U.extended_pictographic cp

(* byte offsets where clusters start, followed by the length *)
let bounds s : int array =
  let n = String.length s in
  if n = 0 then [| 0 |]
  else begin
    let out = ref [ 0 ] in
    let i = ref 0 in
    let first = ref true in
    let prev = ref Other in
    let in_ep = ref false and after_linker = ref false and ri_run = ref 0 and ep_zwj = ref false in
    while !i < n do
      let d = String.get_utf_8_uchar s !i in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar d) in
      let cur = gcb_of cp in
      if not !first then begin
        let no_break =
          match (!prev, cur) with
          | CR, LF -> true
          | (Control | CR | LF), _ -> false
          | _, (Control | CR | LF) -> false
          | L, (L | V | LV | LVT) -> true
          | (LV | V), (V | T) -> true
          | (LVT | T), T -> true
          | _, (Extend | ZWJ) -> true
          | _, Spacing_mark -> true
          | Prepend, _ -> true
          | _ ->
            (!after_linker && incb_of cp = IConsonant)
            || (!ep_zwj && is_ext_pict cp)
            || (!prev = RI && cur = RI && !ri_run mod 2 = 1)
        in
        if not no_break then out := !i :: !out
      end;
      let ep_before = !in_ep in
      in_ep := is_ext_pict cp || (cur = Extend && !in_ep);
      (match incb_of cp with ILinker -> after_linker := true | IExtend -> () | _ -> after_linker := false);
      ri_run := if cur = RI then !ri_run + 1 else 0;
      ep_zwj := cur = ZWJ && ep_before;
      prev := cur;
      first := false;
      i := !i + Uchar.utf_decode_length d
    done;
    Array.of_list (List.rev (n :: !out))
  end

let clusters s =
  let b = bounds s in
  Array.init (Array.length b - 1) (fun k -> String.sub s b.(k) (b.(k + 1) - b.(k)))

(* ASCII text is counted without building the clusters *)
let length s =
  let n = String.length s in
  let rec go i crlf =
    if i >= n then n - crlf
    else
      let c = String.unsafe_get s i in
      if c >= '\x80' then Array.length (bounds s) - 1
      else if c = '\r' && i + 1 < n && s.[i + 1] = '\n' then go (i + 1) (crlf + 1)
      else go (i + 1) crlf
  in
  go 0 0
