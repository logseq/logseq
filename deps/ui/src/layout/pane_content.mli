val hosted_pane_content : Layout_state.t -> main_content:Lui_elements.t -> frame:Layout_plugin.frame -> Layout_model.id -> Lui_elements.t
val payload_title : Pane_document.t option -> Layout_model.payload -> string
val reading_column : Layout_model.id -> float
val block_label : string -> string
val truncate_title : string -> string
val display_title : (string -> string option) -> string -> string
