type t
(** A display projection of a CodeMirror document. The source is unchanged.
    Each visible folded range is replaced with one ellipsis. *)

val project : string -> unit Codemirror_ml_state.Range_set.t -> t option
(** Convert UTF-16 fold ranges to a UTF-8 display projection. *)

val compose : t -> string -> first:int -> last:int -> inserted:int -> t option
(** Project transient IME text. [first] and [last] are the replaced source
    byte offsets, and [inserted] is the byte length of the marked text. *)

val text : t -> string
val to_display : t -> int -> int
val to_source : t -> int -> int
(** Convert byte offsets between visible and source text. Positions inside a
    folded range map to the start of the corresponding placeholder. *)

val is_placeholder : t -> int -> bool

val placeholder_range : t -> int -> (int * int) option
(** Source byte range represented by the placeholder at a display byte offset. *)
