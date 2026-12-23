val webview_view_hook : (id:string -> Lui_elements.t) option ref
module S = Editor_state
val dom :
  ?key:string ->
  ?tag:string ->
  ?attrs:(string * string) list ->
  ?events:string ->
  ?style_class:string ->
  ?style_class_signal:Lui_protocol.wire_value Signal.signal ->
  ?attrs_signal_v:Lui_protocol.wire_value Signal.signal ->
  ?text_signal:Lui_protocol.wire_value Signal.signal ->
  ?id_signal:Lui_protocol.wire_value Signal.signal ->
  ?ext_props:(string * Lui_protocol.wire_value) list ->
  ?ext_prop_signals:(string * Lui_protocol.wire_value Signal.signal) list ->
  ?id:string ->
  ?text:string ->
  ?on_dom_event:(string -> string option -> unit) ->
  Lui_elements.t list -> Lui_elements.t
val page_hash : string -> string
val breadcrumb_row :
  ?padding_vertical:int ->
  (string * string * string) list -> Lui_elements.t list
val zoom_breadcrumbs : Model.page -> Lui_elements.t list
val is_block_route : Model.page -> bool
val set_icons : string list -> Icon_picker.choice -> unit
val page_title_el : ?pane_scope:string -> Model.t -> Model.page -> Lui_elements.t
val fold_arrow :
  ?on_click:(unit -> unit) -> ?collapsed:bool -> string -> Lui_elements.t
val foldable_content : string -> Lui_elements.t -> Lui_elements.t
val references_view :
  page_uuid:string -> has_refs:bool -> unit -> Lui_elements.t
val today_queries : Model.page -> Lui_elements.t
val library_add_pages_button : string -> Lui_elements.t
val same_page_route : Model.t -> Model.t -> bool
val top_eq : Model.t -> Model.t -> bool
val object_tabs_el :
  ?view:(kind:Views_view.V.inst_kind ->
         owner:Views_view.V.W.t -> Views_view.t) ->
  key_prefix:string -> Model.page -> Lui_elements.t
val region : Model.t Signal.signal -> Lui_elements.t
val journals_view_ms : ?outline:Outline_viewport_state.t -> Model.t Signal.signal -> Lui_elements.t
val page_tabs_el : Model.t -> Lui_elements.t
val page_view_ms : Model.t Signal.signal -> Lui_elements.t
