module D = Web_dom
module U = Pdf_utils
module S = Pdf_state
val set_active_viewer : S.viewer option -> unit
val jso : (Js.Dict.key * Js.Json.t) list -> Js.Json.t
type mount = {
  identity : string;
  container : D.el;
  mutable doc : Js.Json.t option;
  mutable viewer : S.viewer option;
  mutable interactables : Js.Json.t list;
  mutable generation : int;
  mutable ref_timers : int list;
}
val apply_ref_hl : ?delay:int -> mount -> S.viewer -> unit
val install : unit -> unit
