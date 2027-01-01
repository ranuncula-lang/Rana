(* As in zarith, which leaves out the comparisons too: numbers are compared with the polymorphic ones. *)
type t

val zero : t
val one : t
val of_int : int -> t
val ( ~$ ) : int -> t
val of_int64 : int64 -> t
val of_int64_unsigned : int64 -> t
val of_int32_unsigned : int32 -> t
val to_int : t -> int
val to_int64_unsigned : t -> int64
val to_int32_unsigned : t -> int32
val ( + ) : t -> t -> t
val ( - ) : t -> t -> t
val ( * ) : t -> t -> t
val ( / ) : t -> t -> t
val div : t -> t -> t
val ( mod ) : t -> t -> t
val div_rem : t -> t -> t * t
val erem : t -> t -> t
val gcd : t -> t -> t
val lcm : t -> t -> t
val pred : t -> t
val succ : t -> t
val numbits : t -> int
val size : t -> int
val is_odd : t -> bool
val ( lsl ) : t -> int -> t
val ( asr ) : t -> int -> t
val ( land ) : t -> t -> t
val powm : t -> t -> t -> t
val powm_sec : t -> t -> t -> t
val invert : t -> t -> t
val probab_prime : t -> int -> int
val nextprime : t -> t
val to_string : t -> string
val pp_print : Format.formatter -> t -> unit
