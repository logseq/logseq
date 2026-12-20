module Number :
  sig
    type t = Decimal of bool * string * int | Special of float
    val strip : string -> string
    val make : bool -> string -> int -> t
    val compare_unsigned : String.t -> String.t -> int
    val digit : string -> int -> int
    val character : int -> char
    val add_unsigned : string -> string -> string
    val subtract_unsigned : string -> string -> string
    val multiply_unsigned : string -> string -> string
    val divide_unsigned : string -> String.t -> string * string
    val zeros : string -> int -> string
    val of_string : string -> t
    val of_float : float -> t
    val to_float : t -> float
    val neg : t -> t
    val abs : t -> t
    val add : t -> t -> t
    val sub : t -> t -> t
    val mul : t -> t -> t
    val div : t -> t -> t
    val pow : t -> t -> t
    val sqrt : t -> t
    val format : t -> string
  end
type state = {
  s : string;
  mutable i : int;
  env : (string, Number.t) Hashtbl.t;
}
val results : string -> string list
val container_el : ?key:string -> unit -> Lui_elements.t
val output_el : ?key:string -> string -> Lui_elements.t
