module L = Layout_model
val main_tab_strip : Model.t Signal.signal -> Lui_elements.t
val reading_column : Layout_model.id -> float
val header_background : Model.t Signal.signal -> string Signal.signal
val split_controls : Model.t Signal.signal -> Lui_elements.t
val render : Model.t Signal.signal -> main_content:Lui_elements.t -> Lui_elements.t
val render_strip : Layout_state.t -> Lui_elements.t
val block_label : string -> string
val truncate_title : string -> string
val display_title : (string -> string option) -> string -> string
