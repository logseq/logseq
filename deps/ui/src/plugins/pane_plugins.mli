val register : Core_plugins.id -> icon:string -> create:(unit -> Layout_model.payload) ->
  (frame:Layout_plugin.frame -> Layout_model.id -> string -> Lui_elements.t) -> unit
val available : Model.t -> (Core_plugins.plugin * string * (unit -> Layout_model.payload)) list
val unavailable : unit -> Lui_elements.t
val view : frame:Layout_plugin.frame -> Core_plugins.id -> Layout_model.id -> string -> Lui_elements.t
