val is_terminal : Lui_store.t -> int -> bool

val paint :
  blink_on:bool -> ime:Lui_ime.state -> measure:(int -> string -> float * float) ->
  Lui_paint.ctx -> Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list

val caret : int -> Lui_scene.rect -> (Lui_scene.rect * bool) option

val cancel_drag : unit -> unit
val selection_text : Lui_store.t -> int -> string option

val handle_input :
  Lui_store.t ->
  motion_mods:Lui_window.Input.mods ->
  scale:float ->
  rect_of:(int -> Lui_scene.rect) ->
  hit_path:(x:float -> y:float -> int list) ->
  focused:int ->
  drop:(x:float -> y:float -> string -> unit) ->
  focus:(int -> Lui_window.action list) ->
  Lui_window.Input.t -> bool * Lui_window.action list

val pump : Lui_store.t -> focused:int -> int list
val active : unit -> bool
