type env = {
  store : unit -> Lui_store.t;
  scale : unit -> float;
  images : Host_images.t;
  live_rect : int -> Lui_scene.rect option;
}
val find_main_content : Lui_store.t -> int option
val node_has_class : Lui_store.t -> int -> string -> bool
val find_block_node : Lui_store.t -> string -> int option
val render :
  env ->
  target:[ `Block of string | `Page | `Plugin_surface of string * string ] ->
  transparent:bool -> unit -> (string * int * int) option
val find_plugin_surface_canvas : Lui_store.t -> string -> string -> int option
