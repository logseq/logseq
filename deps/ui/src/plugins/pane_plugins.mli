val register : Core_plugins.id -> icon:string -> create:(unit -> Layout_model.payload) ->
  (frame:Layout_plugin.frame -> Layout_model.id -> string -> Lui_elements.t) -> unit
val available : Model.t -> (Core_plugins.id * string * string * (unit -> Layout_model.payload)) list
val unavailable : unit -> Lui_elements.t
val view : frame:Layout_plugin.frame -> Core_plugins.id -> Layout_model.id -> string -> Lui_elements.t

type terminal_view = frame:Layout_plugin.frame -> Layout_model.id -> string -> Lui_elements.t
val register_terminal : Core_plugins.id -> wrap:(view:terminal_view -> terminal_view) ->
  scope:(Model.t -> string option) -> live:(string option -> string list -> string list) ->
  reconcile:(string list -> unit) -> unit
val terminal_view : terminal_view -> terminal_view
type scopes
val terminal_scopes : Model.t -> scopes
val live_sessions : scopes -> string list -> string list
val reconcile : string list -> unit
