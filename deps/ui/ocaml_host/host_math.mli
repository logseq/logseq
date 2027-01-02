module Lui_text = Host_platform.Text
type ink = { r : int; g : int; b : int; }
val prepare :
  ?ink:string ->
  ?font_size:float ->
  dark:bool -> tex:string -> display:bool -> unit -> ((unit -> Lui_scene.image), string) result
val pointer_hit :
  store:Lui_store.t ->
  rect_of:(int -> Lui_scene.rect) ->
  text_layout:(int -> string -> Lui_text.layout * float * float) ->
  scale:float -> node:int -> x:float -> y:float -> Edit_runs.math_hit option
