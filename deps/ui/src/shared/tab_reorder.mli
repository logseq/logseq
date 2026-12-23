(** Horizontal tab reordering shared by workspace tabs and view tabs. *)

type rect = float * float * float * float
(** left, top, width, height of a measured tab *)

type preview = {
  from_index : int;
  to_index : int;
  offset : float;  (** horizontal offset of the grabbed tab *)
  shift : float;  (** distance the crossed tabs move to make room *)
}

val preview : gap:float -> source:int -> delta:float -> rect array -> preview
(** [preview ~gap ~source ~delta slots] places the tab at [source] [delta]
    pixels from where it was grabbed, clamped to the strip, and names the
    index it would drop at. *)

val offset : int -> preview option -> float
(** Horizontal offset of the tab at an index under a preview. *)

val motion :
  animate_idle_layout:bool ->
  int Signal.signal -> preview option Signal.signal -> Lui_elements.t -> Lui_elements.t
(** Applies the preview offset, stacking and transition to the tab whose
    strip index the first signal carries. The tab must be relatively
    positioned. *)
