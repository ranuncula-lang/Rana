(* Diagnostics (reference "Diagnostics"). Every message has a code. *)
open Source

type kind = Syntax | Type | Run | Warning

let kind_text = function
  | Syntax -> "syntax error" | Type -> "type error" | Run -> "runtime error" | Warning -> "warning"

type warn = { wpos : pos; wcode : string; wmsg : string }

type err = {
  kind : kind; code : string; msg : string; pos : pos option;
  related : (pos * string) list;
  mutable warnings : warn list; (* found before the error *)
}

(* found before evaluation: exit code 2 *)
exception Error of err

(* a failure during evaluation (code, message): exit code 3 *)
exception Runtime of string * string

let fail ?(related = []) kind code msg pos = raise (Error { kind; code; msg; pos; related; warnings = [] })
let syntax p code msg = fail Syntax code msg (Some p)
let type_err p code msg = fail Type code msg (Some p)
let runtime msg = raise (Runtime ("R0001", msg))
let runtime_code code msg = raise (Runtime (code, msg))
let internal msg = raise (Runtime ("R0999", "internal error: " ^ msg))
let warn wpos wcode wmsg = { wpos; wcode; wmsg }

(* control characters are written as in inspect *)
let safe ?(keep_tab = true) s =
  let b = Buffer.create (String.length s) in
  Cp.iter
    (fun c ->
      if c = 9 && keep_tab then Buffer.add_char b '\t'
      else if c = 10 then Buffer.add_string b "\\n"
      else if c = 9 then Buffer.add_string b "\\t"
      else if c < 0x20 || (c >= 0x7f && c < 0xa0) then Buffer.add_string b (Printf.sprintf "\\u{%X}" c)
      else Cp.add b c)
    s;
  Buffer.contents b

let escape s = safe ~keep_tab:false s

let quoted p =
  let ln, start = line_of p.src p.off in
  let col = p.off - start + 1 in
  let line = line_text p.src ln in
  let cps = Cp.array line in
  let pre = safe (Cp.slice cps 0 (min (col - 1) (Array.length cps))) in
  let pad = Buffer.create 16 in
  Cp.iter (fun c -> Buffer.add_char pad (if c = 9 then '\t' else ' ')) pre;
  (ln, col, safe line, Buffer.contents pad)

let render kind code msg pos related =
  let head = Printf.sprintf "%s [%s]" (kind_text kind) code in
  let text = escape msg in
  match pos with
  | None -> head ^ ": " ^ text
  | Some p ->
    let ln, col, line, pad = quoted p in
    let main = Printf.sprintf "%s:%d:%d: %s: %s\n  %s\n  %s^" (safe p.src.name) ln col head text line pad in
    if kind = Warning then main
    else
      main
      ^ String.concat ""
          (List.map
             (fun (q, note) ->
               let l2, c2, line2, pad2 = quoted q in
               Printf.sprintf "\n%s:%d:%d: note: %s\n  %s\n  %s^" (safe q.src.name) l2 c2 (escape note) line2 pad2)
             related)

let render_err e = render e.kind e.code e.msg e.pos e.related
let render_warn w = render Warning w.wcode w.wmsg (Some w.wpos) []
let render_runtime code msg = Printf.sprintf "runtime error [%s]: %s" code (escape msg)
