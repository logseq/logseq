val standard_kind : Lui_ui.ui_context -> int -> Lui_protocol.node_kind
val pressable : on_press:(unit -> unit) -> Lui_elements.t -> Lui_elements.t
val pointer_enter :
  on_pointer_enter:(unit -> unit) -> Lui_elements.t -> Lui_elements.t
val class_signal :
  'a Signal.signal -> ('a -> string) -> Lui_elements.t -> Lui_elements.t
val prop_signal :
  Lui_protocol.Property_map.key ->
  'a Signal.signal -> ('a -> string) -> Lui_elements.t -> Lui_elements.t
val int_prop :
  Lui_protocol.Property_map.key ->
  ?value:int ->
  ?value_signal:int Signal.signal -> Lui_elements.t -> Lui_elements.t
val string_prop :
  Lui_protocol.Property_map.key ->
  ?value:string ->
  ?value_signal:string Signal.signal -> Lui_elements.t -> Lui_elements.t
val float_prop :
  Lui_protocol.Property_map.key ->
  ?value:float ->
  ?value_signal:float Signal.signal -> Lui_elements.t -> Lui_elements.t
val mock_text_style : string
val ghost_btn_cls : ?extra:string -> unit -> string
val viewport_cover : Lui_elements.t -> Lui_elements.t
val hit_transparent : Lui_elements.t -> Lui_elements.t
val mock_text : key:string -> Lui_elements.t
val editor_inner : key:string -> Lui_elements.t list -> Lui_elements.t
val editor_wrapper :
  ?on_appear:(unit -> unit) ->
  key:string -> id:string -> Lui_elements.t list -> Lui_elements.t
val rotating_arrow : string -> Lui_elements.t
module Prop :
  sig
    type t
    type s
    val set : Lui_ui.ui_context -> int -> t -> unit
    val set_signal : Lui_ui.ui_context -> int -> s -> unit
    val font_size : string -> t
    val variant : Lui_elements.variant -> t
    val main : Lui_elements.main_alignment -> t
    val s_font_size : string Signal.signal -> s
    val line_height : string -> t
    val font_weight : int -> t
    val font_style : string -> t
    val font_family : string -> t
    val letter_spacing : float -> t
    val text_decoration : string -> t
    val transition : string -> t
    val shadow : string -> t
    val s_shadow : string Signal.signal -> s
    val hover_shadow : string -> t
    val s_hover_shadow : string Signal.signal -> s
    val pressed_shadow : string -> t
    val focus_shadow : string -> t
    val focus_within_background : string -> t
    val focus_within_border : string -> t
    val selected_shadow : string -> t
    val selected_hover_shadow : string -> t
    val hover_background : string -> t
    val s_hover_background : string Signal.signal -> s
    val hover_foreground : string -> t
    val hover_border : string -> t
    val pressed_background : string -> t
    val selected_background : string -> t
    val background : string -> t
    val s_background : string Signal.signal -> s
    val foreground : string -> t
    val s_foreground : string Signal.signal -> s
    val border_color : string -> t
    val border_width : int -> t
    val corner_radius : int -> t
    val opacity : float -> t
    val image_fit : [ `fill | `fit ] -> t
    val label_opacity : float -> t
    val indicator_border_color : string -> t
    val checked_indicator_border_color : string -> t
    val hover_opacity : float -> t
    val pressed_opacity : float -> t
    val disabled_opacity : float -> t
    val z_index : int -> t
    val pointer_enabled : bool -> t
    val grow : float -> t
    val gap : int -> t
    val padding : int -> t
    val padding_horizontal : int -> t
    val padding_vertical : int -> t
    val padding_top : int -> t
    val padding_right : int -> t
    val padding_bottom : int -> t
    val padding_left : int -> t
    val margin : int -> t
    val margin_top : int -> t
    val margin_right : int -> t
    val margin_bottom : int -> t
    val margin_left : int -> t
    val width : int -> t
    val s_width : int Signal.signal -> s
    val width_auto : t
    val height : int -> t
    val height_auto : t
    val min_width : int -> t
    val s_min_width : int Signal.signal -> s
    val max_width : int -> t
    val min_height : int -> t
    val max_height : int -> t
    val width_viewport : float -> t
    val height_viewport : float -> t
    val min_width_viewport : float -> t
    val max_width_viewport : float -> t
    val min_height_viewport : float -> t
    val max_height_viewport : float -> t
    val inset : float -> t
    val inset_top : float -> t
    val s_inset_top : float Signal.signal -> s
    val inset_right : float -> t
    val s_inset_right : float Signal.signal -> s
    val inset_bottom : float -> t
    val collision_padding : float -> t
    val inset_left : float -> t
    val s_inset_left : float Signal.signal -> s
    val accessibility_label : string -> t
    val s_accessibility_label : string Signal.signal -> s
    val flex_wrap : [ `nowrap | `wrap ] -> t
    val position :
      [ `absolute | `fixed | `relative | `static_ | `sticky ] -> t
    val overflow : [ `auto | `hidden | `visible ] -> t
    val s_overflow : [ `auto | `hidden | `visible ] Signal.signal -> s
    val white_space : [ `normal | `nowrap | `pre_wrap ] -> t
    val text_overflow : [ `clip | `ellipsis ] -> t
    val user_select : [ `none | `text ] -> t
    val cursor : [ `default | `pointer | `text ] -> t
    val s_cursor : [ `default | `pointer | `text ] Signal.signal -> s
    val display :
      [ `block | `contents | `inline | `inline_block | `inline_flex | `none ] ->
      t
  end
