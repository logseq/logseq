module L = Layout_model
type context = Layout_plugin.context
type canvas_content = Layout_plugin.canvas_content
type provider = Layout_plugin.provider
val default_layout_provider : provider
val register_layout_provider : provider -> unit
val reset_layout_provider : unit -> unit
val main_tab_strip : Model.t Signal.signal -> Lui_elements.t
val reading_column : Layout_model.id -> float
val header_background : Model.t Signal.signal -> string Signal.signal
val split_controls : Model.t Signal.signal -> Lui_elements.t
val render : Model.t Signal.signal -> main_content:Lui_elements.t -> Lui_elements.t
val block_label : string -> string
val truncate_title : string -> string
val display_title : (string -> string option) -> string -> string
