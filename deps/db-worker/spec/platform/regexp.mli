(* ECMAScript Unicode mode (\uXXXX escapes are
   supported). Case-sensitive by default like cljs re-pattern; pass
   ~caseless:true where the cljs regex carries (?i)/"i". replace
   substitutes the FIRST match via a callback, mirroring
   String.prototype.replace with a function replacer; replace_all
   mirrors the /g variant. *)
type t

type re_match =
  { groups : string option array  (** groups.(0) is the whole match *)
  ; offset : int  (** host offset (native bytes, JS UTF-16 units) of the whole match *)
  ; last : int  (** host offset (native bytes, JS UTF-16 units) just past the whole match *) }

val compile : ?caseless:bool -> string -> t

val test : t -> string -> bool

val exec : ?pos:int -> t -> string -> re_match option

(** Non-overlapping matches. Advance one scalar after a zero-width hit. *)
val matches : ?pos:int -> t -> string -> re_match Seq.t

val replace
  :  t
  -> f:(match_:string
        -> groups:string option array
        -> offset:int
        -> input:string
        -> string)
  -> string
  -> string

val replace_all
  :  t
  -> f:(match_:string
        -> groups:string option array
        -> offset:int
        -> input:string
        -> string)
  -> string
  -> string
