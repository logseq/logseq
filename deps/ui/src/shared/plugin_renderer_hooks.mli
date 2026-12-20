val fire_macro_hook :
  (Plugin_protocol.plugin_id ->
   slot:string ->
   name:string -> arguments:string list -> block_uuid:string -> unit)
  ref
val dispatch_macro_hook :
  (Plugin_protocol.plugin_id -> slot:int -> args:Json.t -> unit) ref
val fire_link_hover_hook : (Json.t -> unit) ref
type macro_dispatch = slot:int -> args:Json.t -> unit
val render_tree_hook :
  (macro_dispatch -> Plugin_ui.node -> Lui_elements.t) ref
