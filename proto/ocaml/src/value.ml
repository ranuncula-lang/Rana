(* Run-time values, intermediate code and the evaluator's continuations. They refer to each other, so their types
   are defined together. *)

(* a constructor: its display name, its type, its position among the type's constructors, its number of fields *)
type ctor = {
  cname : string;
  type_name : string;
  tag : int;
  arity : int;
  fields : string list option;
  strict : bool list;
}

let any_strict c = List.mem true c.strict

type value =
  | Int of int                       (* an integer that fits in an int, except min_int *)
  | Rat of Big.t * Big.t             (* any other Num: reduced, denominator positive *)
  | Float of float
  | Text of string                   (* UTF-8 *)
  | Regex of string
  | Con of ctor * thunk array        (* fields are thunks *)
  | Clo of int * code * env * thunk array (* parameters, body, environment, arguments already given *)
  | Prim of prim * thunk array       (* a built-in, possibly partially applied *)
  | Resumption of resumption
  | Array of thunk array
  | Bytes of string
  | Tree of tree                     (* Map and Set *)
  | Seed of int64 array
  (* computations of type Eff: building one does nothing *)
  | Io_pure of thunk
  | Io_then of thunk * thunk
  | Io_op of string * thunk array
  | Io_act of action * thunk array
  | Io_handle of thunk * handler
  | Io_resume of resumption * thunk
  | Io_all of thunk
  (* the states of a thunk that has no value yet *)
  | Delay of code * env
  | Later of thunk * thunk array     (* an application, made by a built-in *)
  | Ind of thunk * int               (* the same value as another thunk; the number is a mark of strict-deep or 0 *)
  | Blackhole                        (* being evaluated *)
  (* what a built-in returns to continue the machine in tail position *)
  | Tail_force of thunk
  | Tail_apply of value * thunk array
  | Tail_run of thunk
  | Tail_need of thunk * rest        (* evaluate the thunk, then go on with its value *)
  | Tail_call of value * thunk array * rest (* apply the function, then go on with the result *)

and thunk = { mutable v : value; mutable m : int (* the last count of Live that came by *) }
and env = { vals : thunk array; up : env }

(* a weight-balanced tree; a Set has unit values *)
and tree = Leaf | Node of int * thunk * thunk * tree * tree (* size, key, value, left, right *)

(* No function values here: a built-in is a tag, which Prims.call takes apart in one match. A call through a closure is
   slow in wasmtime *)
and prim = {
  name : string;
  parity : int;
  strict_args : int; (* bit set of the arguments evaluated before the call *)
  op : op;
}

(* a host operation of Io. With fails, the result is a Result and `Err e` becomes `Fail.fail e` *)
and action = { key : string; fails : bool; stdio : bool; run : op }

and op =
   | Array_length | Array_to_list | Bytes_compare | Bytes_concat | Bytes_eq_is | Bytes_inspect | Bytes_length
   | Eff_add_io | Eff_pure | Eff_then | Float_abs | Float_add | Float_div | Float_eq_is | Float_ge_is | Float_gt_is
   | Float_inf | Float_inspect | Float_le_is | Float_lt_is | Float_mod | Float_mul | Float_nan | Float_neg
   | Float_pow | Float_sub | Float_to_text | All_io | Io_seed | Io_sleep | Json_of_float | Json_parse | Json_write
   | Json_write_pretty | List_back_info | List_best | List_concat | List_filter | List_fold | List_length | List_map
   | List_range_until | List_reverse | List_unique | Map_filter | Map_filter_with_key | Map_from_list
   | Map_from_list_with | Map_get | Map_has_is | Map_insert | Map_insert_with | Map_map | Map_map_with_key
   | Map_remove | Map_size | Map_union_with | Map_update | Map_values | Math_ceil | Math_cos | Math_e | Math_exp
   | Math_floor | Math_log | Math_pi | Math_round | Math_round_away | Math_sin | Math_sqrt | Math_tan | Num_add
   | Num_ceil | Num_compare | Num_divide | Num_eq_is | Num_floor | Num_ge_is | Num_gt_is | Num_le_is | Num_lt_is
   | Num_mod | Num_mul | Num_neg | Num_pow | Num_round | Num_round_away | Num_sub | Num_to_text | Num_trunc
   | Random_float | Random_int | Regex_checked | Regex_pattern | Set_difference | Set_filter | Set_fold
   | Set_from_list | Set_has_is | Set_insert | Set_intersection | Set_remove | Set_size | Set_subset_is
   | Set_to_list | Set_union | Test_eq_reason | Text_compare | Text_concat | Text_empty_is | Text_eq_is | Text_ge_is
   | Text_gt_is | Text_le_is | Text_length | Text_lt_is | Text_quote | Text_reverse | Time_of_ms | Time_parse_iso
   | Time_to_ms | Time_weekday | Time_write_iso | Url_decode | Url_encode | Url_parse | Url_segments | Url_write
   | Entry_failed | Inspect_field | Strict | Array_empty | Array_get | Array_of | Array_push | Array_set | Bytes_get
   | Bytes_of | Bytes_of_hex | Bytes_of_text | Bytes_slice | Bytes_to_hex | Bytes_to_nums | Bytes_to_text
   | Debug_trace | Eff_run | Float_to_fixed | Float_to_num | Float_total_compare | Io_args | Io_current_dir
   | Io_dir_is | Io_env | Io_eprint | Io_eprintln | Io_exists_is | Io_exit | Io_file_is | Io_glob | Io_list_dir
   | Io_make_dir | Io_monotonic | Io_now | Io_print | Io_println | Io_read_all | Io_read_all_bytes | Io_read_bytes
   | Io_read_file | Io_read_line | Io_real_path | Io_remove_file | Io_run | Io_utc_offset | Io_write_bytes
   | Io_write_file | List_range | List_sort_by | Map_empty | Map_keys | Map_singleton | Map_to_pairs | Math_pow
   | Num_checked_div | Num_checked_mod | Num_denominator | Num_integer_is | Num_numerator | Num_quot | Num_to_fixed
   | Num_to_float | Path_absolute_is | Path_extension | Path_join | Path_join_all | Path_name | Path_normalize
   | Path_parent | Path_relative_to | Path_split | Path_stem | Path_under_is | Path_with_extension | Path_with_name
   | Path_with_stem | Random_seed_of | Regex_compile | Regex_find | Regex_find_all | Regex_groups | Regex_matches_is
   | Regex_named_groups | Regex_replace | Regex_split | Set_empty | Set_singleton | Test_run_io | Text_code_points
   | Text_contains_is | Text_ends_with_is | Text_from_code_points | Text_get | Text_graphemes | Text_index_of
   | Text_join | Text_lines | Text_lower | Text_pad_end | Text_pad_start | Text_repeat | Text_replace | Text_slice
   | Text_split | Text_starts_with_is | Text_to_num | Text_trim | Text_trim_end | Text_trim_start | Text_upper
   | Text_words | Strict_deep
  | Resume
  | Make of ctor                     (* a constructor as a function *)
  | Perform of string                (* an operation of an effect *)
  | Act of action
  | Http_send                       (* Http.send, done by the host when nothing handles it *)
  | Has_get of int                   (* the values of `(has ...)` types *)
  | Has_pack
  | Has_narrow of int list
  | Json_num of string * int * bool  (* the digits, the exponent of 10, whether negative *)
  | Extern_call of string
  | Missing of string

(* the rest of a built-in that waits for a value: what it does with the value is in Prims.resume *)
and rest =
  | Items of thunk list * op * thunk array (* reading a list: its elements so far (reversed), for Prims.with_items *)
  | Join of thunk * string list      (* Text.join: the separator, the texts so far (reversed); waits for the list *)
  | Join_item of thunk * string list * thunk
  | Join_end of string list          (* waits for the separator *)
  | Filter of thunk * value          (* the predicate; waits for the list *)
  | Filter_item of thunk * value * thunk * thunk (* the element and the list after it; waits for the Bool *)
  | Fold of thunk * thunk            (* the function, the result so far; waits for the list *)
  | Fold_fn of thunk * thunk * thunk (* the result so far, the element, the list after it; waits for the function *)
  | Fold_item of thunk * thunk       (* the function and the list after the element; waits for the result *)
  | Length of int
  | Reverse of value
  | Redo of action * thunk array     (* run the action; the value itself is not used *)

and handler = {
  keys : string array;
  fns : thunk array;
  wraps : bool array;
  pure : thunk option;
  pure_wrap : bool;
}

(* the frames from an operation up to and including its handler, the handler first. Usable once *)
and resumption = { frames : k list; mutable used : bool }

(* Variables are "which frame outward, which slot" *)
and code =
  | Lit of thunk
  | Ref of int * int
  | Glob of string * thunk
  | Lam of int * code
  | Let of code array * code         (* bindings that see each other: a new frame holds them *)
  | App of code * code array
  (* a built-in with all its arguments: those it evaluates before the call are evaluated without making a thunk *)
  | Num2 of op * code * code         (* an operation on two numbers *)
  | Num2_now of op * code * code     (* Num2 of values known to be there: worked out instead of making a thunk *)
  | Call_prim of prim * code array
  | Seq of code * code               (* `strict`: the first, then the second *)
  | Mk_con of ctor * code array
  | Switch of code * int * int * code * code (* scrutinee, tag, fields, match, otherwise *)
  | If_lit of code * value * code * code
  | No_match of string
  | Mk_handle of code * string array * code array * bool array * code option * bool
  | Select of code * code array      (* arm k applied to the fields of constructor k *)
  | Deferred of code Lazy.t          (* a global, compiled when it is first evaluated *)

(* the evaluator's stack: frames on the heap *)
and k =
  | Base
  | K_update of thunk * value * k    (* the thunk, and its Delay to restore after a failure *)
  | K_apply of thunk array * k
  | K_args of code array * env * k
  | K_prim of prim * thunk array * int * k
  | K_num1 of op * code * env * k    (* waits for the first number; then the second *)
  | K_num2 of op * value * k
  | K_strict of prim * code array * env * thunk array * int * k (* waits for argument i of Call_prim *)
  | K_seq of code * env * k
  | K_rest of rest * k
  | K_again of step * value list * bool * k
    (* do the step again from its start; the results of its calls so far (reversed), and whether to add this one *)
  | K_switch of int * int * code * code * env * k
  | K_if_lit of value * code * code * env * k
  | K_select of code array * env * k
  | K_exec of k
  | K_arm of k
  | K_arm_wrap of k
  | K_then of thunk * k
  | K_handle of handler * k
  | K_all of thunk list * thunk list * k (* computations left, results so far (reversed) *)
  | K_eff_base of eff_base * k

(* a stretch of a built-in that runs without leaving OCaml *)
and step = Call of op * thunk array | Go_on of rest * value

(* which host operations may run: none (Eff.run), all (the entry), standard input and output (Test.run-io) *)
and eff_base = Pure_base | Io_base | Stdio_base

let done_ v = { v; m = 0 }
let rec nil_env = { vals = [||]; up = nil_env }
