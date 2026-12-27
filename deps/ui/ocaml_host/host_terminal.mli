val is_terminal : Lui_store.t -> int -> bool

val paint :
  repaint:(int -> unit) ->
  Lui_paint.ctx -> Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list

val handle_input :
  Lui_store.t ->
  scale:float ->
  rect_of:(int -> Lui_scene.rect) ->
  hit_path:(x:float -> y:float -> int list) ->
  focused:int ->
  focus:(int -> Lui_window.action list) ->
  Lui_window.Input.t -> bool * Lui_window.action list

val pump : Lui_store.t -> focused:int -> int list
val active : unit -> bool
