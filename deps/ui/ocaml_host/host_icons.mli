module J = Yojson.Safe
val install : string -> unit
val count : unit -> int
val svg_of : string -> string option
val with_color : string -> string -> string
val resolved_name : Lui_store.t -> int -> string option
val image_of :
  hooks:Lui_paint.hooks ->
  ?window_focused:(unit -> bool) ->
  Lui_store.t -> float -> int -> Lui_scene.rect -> Lui_scene.image option
val file_image : string -> Lui_scene.image
val svgs : (string, string) Hashtbl.t
val cache : (string * int * int * Lui_scene.color option, Lui_scene.image option) Hashtbl.t
val icon_name : Lui_store.t -> int -> string option
val window_control_metrics : dark:bool -> Window_chrome.metrics option
val set_window_controls_dark : bool -> unit
val refresh_window_control_style : unit -> unit
