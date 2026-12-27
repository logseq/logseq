module D = Logseq_el
val heading_has_rule : string -> bool
val heading_top_margin : string -> int
val heading_rule_bottom_padding : unit -> int
val heading_line_height_px : string -> float
val heading_first_line_height : string -> int
val heading_typography_props : string -> Ui_components.Prop.t list
val wrap :
  ?cls:string ->
  ?tag:string ->
  ?self:string ->
  ?video_macros:Render_inline.video_macro list ->
  ?wrap_attrs:(string * string) list ->
  ?prefix:Lui_elements.t option ->
  ?source_offsets:bool -> ?asset_context:Render_inline.asset_reference ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?highlight:string ->
  ?parsed:Lui_elements.t list -> Js.String.t -> Lui_elements.t
val heading_level : string -> (int * string) option
val heading_content : ?heading:int -> string -> string * int option
val src_block_with_save :
  Js.String.t ->
  (string * Js.String.t * (string -> string) * Js.String.t) option
val src_block : Js.String.t -> (string * Js.String.t) option
val code_block :
  ?self:string ->
  ?extra:Lui_elements.t list ->
  ?editable:bool ->
  ?save_source:(string -> string) ->
  string -> string -> Lui_elements.general Lui_elements.el
val practice_el : eid:int option -> [< `general ] Lui_elements.el
val is_query_block : Model.block -> bool
val is_cards_block : Model.block -> bool
val query_below_el : ?page_title:string -> string -> Lui_elements.t
val quote_surface : ?key:string -> Lui_elements.t list -> Lui_elements.t
val block_els :
  self:string ->
  wrap_attrs:(string * string) list ->
  prefix:Lui_elements.t option -> string -> Lui_elements.t list
val content :
  ?heading:int ->
  ?self:string ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?wrap_attrs:(string * string) list ->
  ?prefix:Lui_elements.t option ->
  ?source_offsets:bool -> ?asset_context:Render_inline.asset_reference -> ?highlight:string -> Js.String.t -> Lui_elements.t
val quote_body : string -> string option
val horizontal_rule : string -> bool
val title_outer_kind :
  Model.block -> [> `block | `flex | `inline | `inline_flex ] option
val title :
  ?heading:int ->
  ?is_cards:bool ->
  ?card_eid:int option ->
  ?self:string ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?wrap_attrs:(string * string) list ->
  ?prefix:Lui_elements.t option ->
  ?highlight:string ->
  ?editable:bool -> ?source_offsets:bool -> string -> Lui_elements.t list
val title_block :
  ?self:string ->
  ?resolved:string ->
  ?annot:bool ->
  ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) ->
  ?highlight:string -> ?editable:bool -> Model.block -> Lui_elements.t list
