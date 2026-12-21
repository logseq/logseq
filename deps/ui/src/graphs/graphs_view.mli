module T = I18n
val short_name : string -> string
val open_in_another_tab : string -> unit
val selector : remove:bool -> Model.t Signal.signal -> Lui_elements.t
val graph_row : string -> Model.t Signal.signal -> Lui_elements.t
val remote_row :
  Model.t Signal.signal ->
  Graphs_ops.remote_graph * float option -> Lui_elements.t
val view : Model.t Signal.signal -> Lui_elements.t
