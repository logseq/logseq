module P = Outliner_projection
module V = Outline_viewport_state
module S = Editor_state
type target = { key : string; scope : string; index : int; }
val cancel : unit -> unit
val jump : string -> unit
