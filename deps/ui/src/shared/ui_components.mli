module P = Lui_protocol
val sv : string -> P.wire_value
val iv : int -> P.wire_value
val fv : float -> P.wire_value
val bv : bool -> P.wire_value
val popover_transition : string
val block_transition : string
val foldable_control :
  ?key:string ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?retain_scroll_position:bool -> Lui_elements.t list -> Lui_elements.t
module Prop = Ui_parts.Prop
val with_props : Prop.t list -> Lui_elements.t -> Lui_elements.t
val block_bullet_color : string
val block_bullet_ring : string
val bullet_link_wrap :
  ?key:string ->
  ?height:int -> ?margin_left:int -> Lui_elements.t list -> Lui_elements.t
val block_bullet :
  ?key:string ->
  ?font_size:float ->
  ?opacity:float ->
  ?opacity_signal:float Signal.signal ->
  ?data_attrs:(string * string) list -> unit -> Lui_elements.t
val input :
  ?background:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?style:Lui_elements.Slot_style.typography_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?foreground:string ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?label:string ->
  ?autofocus:bool ->
  ?submit_on_blur:bool ->
  ?read_only:bool ->
  ?read_only_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_input:(string -> unit) ->
  ?on_submit:(unit -> unit) ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?kind:Lui_elements.input_kind ->
  ?transition:string ->
  Lui_elements.t list -> [< `general | `toolbar_item ] Lui_elements.el
val form_input :
  ?background:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?style:Lui_elements.Slot_style.typography_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?foreground:string ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?label:string ->
  ?autofocus:bool ->
  ?submit_on_blur:bool ->
  ?read_only:bool ->
  ?read_only_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_input:(string -> unit) ->
  ?on_submit:(unit -> unit) ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?kind:Lui_elements.input_kind ->
  ?transition:string ->
  Lui_elements.t list -> [< `general | `toolbar_item ] Lui_elements.el
val text_field :
  ?background:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?style:Lui_elements.Slot_style.typography_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?foreground:string ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?label:string ->
  ?autofocus:bool ->
  ?submit_on_blur:bool ->
  ?read_only:bool ->
  ?read_only_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_input:(string -> unit) ->
  ?on_submit:(unit -> unit) ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?transition:string ->
  Lui_elements.t list -> [< `general | `toolbar_item ] Lui_elements.el
val secure_field :
  ?background:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?style:Lui_elements.Slot_style.typography_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?foreground:string ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?label:string ->
  ?autofocus:bool ->
  ?submit_on_blur:bool ->
  ?read_only:bool ->
  ?read_only_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_input:(string -> unit) ->
  ?on_submit:(unit -> unit) ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?transition:string ->
  Lui_elements.t list -> [< `general | `toolbar_item ] Lui_elements.el
val textarea :
  ?background:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?key:string ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?foreground:string ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?label:string ->
  ?autofocus:bool ->
  ?submit_on_enter:bool ->
  ?submit_on_blur:bool ->
  ?read_only:bool ->
  ?read_only_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?selection_anchor:int ->
  ?selection_anchor_signal:int Signal.signal ->
  ?selection_head:int ->
  ?selection_head_signal:int Signal.signal ->
  ?on_input:(string -> unit) ->
  ?on_selection_change:(Lui_elements.selection -> unit) ->
  ?on_edit:(Lui_elements.edit -> unit) ->
  ?on_submit:(unit -> unit) ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_navigation_key:(Lui_elements.navigation_key -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.t
val form_textarea :
  ?background:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?key:string ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?foreground:string ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?label:string ->
  ?autofocus:bool ->
  ?submit_on_enter:bool ->
  ?submit_on_blur:bool ->
  ?read_only:bool ->
  ?read_only_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?selection_anchor:int ->
  ?selection_anchor_signal:int Signal.signal ->
  ?selection_head:int ->
  ?selection_head_signal:int Signal.signal ->
  ?on_input:(string -> unit) ->
  ?on_selection_change:(Lui_elements.selection -> unit) ->
  ?on_edit:(Lui_elements.edit -> unit) ->
  ?on_submit:(unit -> unit) ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_navigation_key:(Lui_elements.navigation_key -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.t
val checkbox :
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?checked:bool ->
  ?checked_signal:bool Signal.signal ->
  ?label:string ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_toggle:(bool -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.t
val overlay_typography : Lui_elements.t -> Lui_elements.t
val page_heading :
  ?margin_bottom:int -> key:string -> value:string -> unit -> Lui_elements.t
val faded_link :
  ?key:string -> url:string -> text:string -> unit -> Lui_elements.t
val panel_background : string
val control_foreground : string
val control_secondary : string
val row_hover : string
val control_hover : string
val control_pressed : string
val choice_feedback : Lui_elements.t -> Lui_elements.t
val row_feedback : Lui_elements.t -> Lui_elements.t
val select_feedback :
  ?disabled_signal:bool Signal.signal -> Lui_elements.t -> Lui_elements.t
val button :
  text:string ->
  ?text_signal:string Signal.signal ->
  ?icon:Lui_elements.icon ->
  ?icon_signal:Lui_elements.icon Signal.signal ->
  ?icon_placement:Lui_elements.icon_placement ->
  ?label:string ->
  ?label_signal:string Signal.signal ->
  ?size:Lui_elements.button_size ->
  ?style:Lui_elements.Slot_style.text_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  variant:Lui_elements.variant ->
  ?text_alignment:Lui_elements.text_alignment ->
  ?selected:bool ->
  ?selected_signal:bool Signal.signal ->
  ?autofocus:bool ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_press:(unit -> unit) ->
  ?on_long_press:(unit -> unit) ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_down:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_up:(Lui_elements.pointer_detail -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?tooltip:string ->
  ?tooltip_signal:string Signal.signal ->
  ?shortcut_hint:string ->
  ?shortcut_hint_signal:string Signal.signal ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.t
val toned_button :
  tone:Plugin_ui.action_tone -> text:string -> label:string -> ?key:string ->
  ?accessibility_identifier:string -> ?style_class:string -> ?icon:Lui_elements.icon ->
  ?disabled_signal:bool Signal.signal -> ?tooltip:string -> on_press:(unit -> unit) ->
  Lui_elements.t list -> Lui_elements.t
val icon_button :
  icon:Lui_elements.icon ->
  ?icon_signal:Lui_elements.icon Signal.signal ->
  ?icon_placement:Lui_elements.icon_placement ->
  label:string ->
  ?label_signal:string Signal.signal ->
  ?size:Lui_elements.control_size ->
  ?style:Lui_elements.Slot_style.text_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  variant:Lui_elements.variant ->
  ?text_alignment:Lui_elements.text_alignment ->
  ?selected:bool ->
  ?selected_signal:bool Signal.signal ->
  ?autofocus:bool ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_press:(unit -> unit) ->
  ?on_long_press:(unit -> unit) ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_down:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_up:(Lui_elements.pointer_detail -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?tooltip:string ->
  ?tooltip_signal:string Signal.signal ->
  ?shortcut_hint:string ->
  ?shortcut_hint_signal:string Signal.signal ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.t
val toolbar_button :
  text:string ->
  ?text_signal:string Signal.signal ->
  ?icon:Lui_elements.icon ->
  ?icon_signal:Lui_elements.icon Signal.signal ->
  ?icon_placement:Lui_elements.icon_placement ->
  ?label:string ->
  ?label_signal:string Signal.signal ->
  ?size:Lui_elements.button_size ->
  ?style:Lui_elements.Slot_style.text_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  variant:Lui_elements.variant ->
  ?text_alignment:Lui_elements.text_alignment ->
  ?selected:bool ->
  ?selected_signal:bool Signal.signal ->
  ?autofocus:bool ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_press:(unit -> unit) ->
  ?on_long_press:(unit -> unit) ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_down:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_up:(Lui_elements.pointer_detail -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?tooltip:string ->
  ?tooltip_signal:string Signal.signal ->
  ?shortcut_hint:string ->
  ?shortcut_hint_signal:string Signal.signal ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.toolbar_el
val toolbar_icon_button :
  icon:Lui_elements.icon ->
  ?icon_signal:Lui_elements.icon Signal.signal ->
  ?icon_placement:Lui_elements.icon_placement ->
  label:string ->
  ?size:Lui_elements.control_size ->
  ?style:Lui_elements.Slot_style.text_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  variant:Lui_elements.variant ->
  ?text_alignment:Lui_elements.text_alignment ->
  ?selected:bool ->
  ?selected_signal:bool Signal.signal ->
  ?autofocus:bool ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?on_press:(unit -> unit) ->
  ?on_long_press:(unit -> unit) ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_down:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_up:(Lui_elements.pointer_detail -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?tooltip:string ->
  ?tooltip_signal:string Signal.signal ->
  ?shortcut_hint:string ->
  ?shortcut_hint_signal:string Signal.signal ->
  ?transition:string -> Lui_elements.t list -> Lui_elements.toolbar_el
val chrome_button : ?hover_foreground:string -> Lui_elements.t -> Lui_elements.t
val tag_link_foreground : string
val tag_link_appearance : ?in_block:bool -> Lui_elements.t -> Lui_elements.t
val leading_toolbar :
  ?safe_area_signal:int Signal.signal ->
  ?padding_horizontal:int ->
  key:string ->
  in_sidebar:'a ->
  safe_area:int ->
  state:'b Signal.signal ->
  is_open:('b -> 'a) ->
  controls:(unit -> Lui_elements.t list) -> unit -> Lui_elements.t
val native_performance :
  label:string ->
  unavailable:string ->
  idle:string ->
  measuring:string -> format_fps:(string -> string) -> unit -> Lui_elements.t
val with_signal_props : Prop.s list -> Lui_elements.t -> Lui_elements.t
val dialog_width : float -> float
val before_modal_mount : (unit -> unit) ref
val dialog :
  ?key:string ->
  ?gap:int ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?padding_top:int ->
  ?padding_bottom:int ->
  ?width:(float -> Float.t) ->
  ?content_sized:bool ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?text:string ->
  ?description:string ->
  ?on_dismiss:(unit -> unit) -> Lui_elements.t list -> Lui_elements.t
val cmdk_modal : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_palette :
  key:string ->
  owner:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_input_row : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_search_input :
  key:string ->
  ?placeholder:string ->
  ?placeholder_signal:string Signal.signal ->
  ?on_blur:(unit -> unit) ->
  text_signal:string Signal.signal ->
  on_text:(string -> unit) -> unit -> Lui_elements.t
val cmdk_scroller :
  key:string -> bottom_pad:int -> Lui_elements.t list -> Lui_elements.t
val cmdk_group :
  key:string ->
  kind:string ->
  last_signal:bool Signal.signal ->
  pad:int ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val cmdk_group_header : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_group_title :
  key:string -> value:string -> on_press:(unit -> unit) -> Lui_elements.t
val cmdk_group_count : key:string -> value:string -> Lui_elements.t
val cmdk_group_more :
  key:string ->
  on_press:(unit -> unit) -> Lui_elements.t list -> Lui_elements.t
val cmdk_item_row :
  key:string ->
  data_attrs_signal:(string * string) list Signal.signal ->
  background_signal:string Signal.signal ->
  shadow_signal:string Signal.signal ->
  hover_background_signal:string Signal.signal ->
  hover_ring_signal:string Signal.signal ->
  cursor_signal:[ `default | `pointer | `text ] Signal.signal ->
  on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  header:Lui_elements.t option -> main:Lui_elements.t -> Lui_elements.t
val cmdk_item_header : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_item_main :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val cmdk_icon_chip :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val cmdk_item_body :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val cmdk_main_text :
  key:string ->
  Lui_elements.t list -> [< `general | `toolbar_item ] Lui_elements.el
val cmdk_info_text :
  key:string ->
  Lui_elements.t list -> [< `general | `toolbar_item ] Lui_elements.el
val cmdk_badge :
  ?compact:bool -> key:string -> value:string -> unit -> Lui_elements.t
val keycap :
  key:string ->
  boxed:bool -> glow:bool -> min_slot:int -> value:string -> Lui_elements.t
val keycap_separator : key:string -> Lui_elements.t
val shortcut_combo :
  key:string ->
  glow:bool -> ?natural_height:bool -> Lui_elements.t list -> Lui_elements.t
val shortcut_separate :
  key:string -> glow:'a -> Lui_elements.t list -> Lui_elements.t
val shortcut_keycaps :
  key:string ->
  style:[> `separate ] ->
  ?glow:bool ->
  ?natural_height:bool -> ?on_primary:bool -> string list -> Lui_elements.t
val shortcut_chord :
  key:string -> ?data_binding:string -> Lui_elements.t list -> Lui_elements.t
val chord_separator : ?value:string -> key:string -> unit -> Lui_elements.t
val compact_key : key:string -> value:string -> Lui_elements.t
val shortcut_compact : key:string -> Lui_elements.t list -> Lui_elements.t
val shortcut_slot :
  key:string ->
  opacity_signal:float Signal.signal -> Lui_elements.t list -> Lui_elements.t
val cmdk_hints_bar :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val cmdk_hints_inner : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_hints_row :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val cmdk_hints_label : key:string -> value:string -> Lui_elements.t
val cmdk_tip : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_hints_group : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_hint_button :
  key:string ->
  label:string ->
  on_press:(unit -> unit) -> Lui_elements.t list -> Lui_elements.t
val cmdk_search_only : key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_search_only_row :
  key:string -> Lui_elements.t list -> Lui_elements.t
val cmdk_search_only_name : key:string -> value:string -> Lui_elements.t
val cmdk_search_only_clear :
  key:string -> label:string -> on_press:(unit -> unit) -> Lui_elements.t
val cmdk_empty : key:string -> Lui_elements.t list -> Lui_elements.t
val tooltip_content :
  key:string ->
  at:float * float -> visible:bool -> Lui_elements.t list -> Lui_elements.t
type form_density = [ `compact | `regular ]
val form_row :
  key:string ->
  label:Lui_elements.t ->
  ?label_extra:Lui_elements.t list ->
  ?detail:Lui_elements.t list ->
  ?binding_hint:Lui_elements.t ->
  ?density:form_density ->
  ?min_height:int -> control:Lui_elements.t -> unit -> Lui_elements.t
val form_label : key:string -> text:string -> unit -> Lui_elements.t
val form_desc : key:string -> value:string -> Lui_elements.t
val search_row :
  key:string ->
  ?on_submit:(unit -> unit) ->
  ?placeholder_signal:string Signal.signal ->
  ?radius:int ->
  ?height:int ->
  ?font_size:string ->
  ?pad_left:int ->
  ?pad_right:int ->
  ?background:string ->
  ?focus_background:string ->
  ?line_height:string ->
  ?focus_shadow:string ->
  ?borderless:bool ->
  ?trailing:Lui_elements.t list ->
  ?autofocus:bool ->
  ?clear_label:string ->
  ?on_clear:(unit -> unit) ->
  ?on_appear:(unit -> unit) ->
  ?on_focus_within:(bool -> unit) ->
  ?input_opacity_signal:float Signal.signal ->
  ?input_identifier:string ->
  ?input_data_attrs:(string * string) list ->
  placeholder:string ->
  text_signal:string Signal.signal ->
  on_text:(string -> unit) -> unit -> Lui_elements.t
val window_header_height : int
val nav_item_height : int
val nav_item :
  key:string ->
  ?icon_background:string ->
  data_id:string ->
  icon:string ->
  text:string ->
  selected_signal:bool Signal.signal ->
  on_press:(unit -> unit) -> unit -> Lui_elements.t
val chip_toggle :
  key:string ->
  radius:int ->
  pad_v:int ->
  pad_h:int ->
  font_size:string ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  checked_signal:bool Signal.signal ->
  ?off_opacity:float ->
  ?on_border:bool ->
  ?on_background:string -> on_toggle:(bool -> unit) -> unit -> Lui_elements.t
val color_swatch :
  key:string ->
  size:int ->
  background:string ->
  on_press:(unit -> unit) ->
  ?selected:bool ->
  ?opacity:float ->
  ?hover_opacity:float ->
  ?border_color:string ->
  ?border_width:int ->
  label:string ->
  ?style_class:string -> Lui_elements.t list -> Lui_elements.t
val property_pill :
  expanded:bool ->
  key:string ->
  id:string ->
  navigate:(Lui_elements.navigation_key -> unit) ->
  Lui_elements.t list -> Lui_elements.t
val plugin_card :
  key:string -> ?classes:string -> Lui_elements.t -> Lui_elements.t
val option_card :
  key:string ->
  thumbnail:Lui_elements.t ->
  label:string ->
  ?identifier:string ->
  ?on_navigate:(Lui_elements.navigation -> unit) ->
  ?width:int ->
  ?height:int ->
  ?disabled:bool ->
  selected_signal:bool Signal.signal ->
  on_press:(unit -> unit) -> unit -> Lui_elements.t
val property_menu_width : int
val property_menu_padding : int
val menu_item :
  ?style:Lui_elements.Slot_style.text_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?icon:Lui_elements.icon ->
  ?icon_signal:Lui_elements.icon Signal.signal ->
  ?selection_placement:Lui_elements.icon_placement ->
  ?variant:Lui_elements.variant ->
  ?size:Lui_elements.control_size ->
  ?selected:bool ->
  ?checked:bool ->
  ?selected_signal:bool Signal.signal ->
  ?checked_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_press:(unit -> unit) ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_down:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_up:(Lui_elements.pointer_detail -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?tooltip:string ->
  ?tooltip_signal:string Signal.signal ->
  ?shortcut_hint:string ->
  ?shortcut_hint_signal:string Signal.signal ->
  ?transition:string ->
  Lui_elements.t list ->
  [< `dropdown_menu_item | `general | `toolbar_item ] Lui_elements.el
val dropdown_menu_item :
  ?style:Lui_elements.Slot_style.text_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?main:Lui_elements.main_alignment ->
  ?cross:Lui_elements.cross_alignment ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_frame:(Lui_elements.frame -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?icon:Lui_elements.icon ->
  ?icon_signal:Lui_elements.icon Signal.signal ->
  ?selection_placement:Lui_elements.icon_placement ->
  ?variant:Lui_elements.variant ->
  ?size:Lui_elements.control_size ->
  ?selected:bool ->
  ?checked:bool ->
  ?selected_signal:bool Signal.signal ->
  ?checked_signal:bool Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_press:(unit -> unit) ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_down:(Lui_elements.pointer_detail -> unit) ->
  ?on_pointer_up:(Lui_elements.pointer_detail -> unit) ->
  ?on_context_menu:(Lui_elements.pointer_detail -> unit) ->
  ?tooltip:string ->
  ?tooltip_signal:string Signal.signal ->
  ?shortcut_hint:string ->
  ?shortcut_hint_signal:string Signal.signal ->
  ?transition:string ->
  Lui_elements.t list -> Lui_elements.dropdown_menu_item_el
val dropdown_menu :
  ?style:Lui_elements.Slot_style.surface_caps Lui_elements.Slot_style.t ->
  ?key:string ->
  ?gap:int ->
  ?grow:float ->
  ?padding:int ->
  ?padding_horizontal:int ->
  ?padding_vertical:int ->
  ?margin:int ->
  ?margin_horizontal:int ->
  ?margin_vertical:int ->
  ?margin_top:int ->
  ?margin_right:int ->
  ?margin_bottom:int ->
  ?margin_left:int ->
  ?background:string ->
  ?foreground:string ->
  ?border_color:string ->
  ?border_width:int ->
  ?corner_radius:int ->
  ?width:int ->
  ?height:int ->
  ?min_width:int ->
  ?max_width:int ->
  ?min_height:int ->
  ?max_height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?container_relative_frame_inset:int ->
  ?accessibility_identifier:string ->
  ?accessibility_identifier_signal:string Signal.signal ->
  ?foreground_signal:string Signal.signal ->
  ?background_signal:string Signal.signal ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?data_attrs_signal:(string * string) list Signal.signal ->
  ?on_appear:(unit -> unit) ->
  ?on_pointer_enter:(unit -> unit) ->
  ?on_pointer_leave:(unit -> unit) ->
  ?target:Lui_elements.dropdown_target ->
  ?target_signal:Lui_elements.dropdown_target Signal.signal ->
  ?on_dismiss:(unit -> unit) ->
  ?transition:string ->
  Lui_elements.dropdown_menu_item_el list ->
  [< `dropdown_menu | `general ] Lui_elements.el
val menu_surface : ?max_height:int -> Lui_elements.t -> Lui_elements.t
val nested_menu_side_offset : parent_padding:int -> float
val submenu :
  ?key:string ->
  ?text:string ->
  ?icon:Lui_elements.icon ->
  ?label:string ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?on_dismiss:(unit -> unit) ->
  Lui_elements.dropdown_menu_item_el list ->
  [< `dropdown_menu_item | `general | `toolbar_item ] Lui_elements.el
val menu_card :
  key:string ->
  ?cls:string ->
  anchor:Lui_elements.anchor ->
  anchor_alignment:Lui_elements.anchor_alignment ->
  ?offset:float ->
  on_dismiss:(unit -> unit) ->
  ?max_height:int ->
  ?data_attrs:(string * string) list ->
  Lui_elements.dropdown_menu_item_el list -> Lui_elements.t
val popover_card :
  key:string ->
  ?cls:string ->
  anchor:Lui_elements.anchor ->
  anchor_alignment:Lui_elements.anchor_alignment ->
  ?offset:float ->
  on_dismiss:(unit -> unit) -> Lui_elements.t list -> Lui_elements.t
val card_shadow : Prop.t
val sub_card_shadow : Prop.t
val dialog_close :
  key:string -> label:string -> on_press:(unit -> unit) -> Lui_elements.t
val action_bar_capsule :
  key:string ->
  ?cls:string ->
  ?border_color:string ->
  ?border_width:int -> Lui_elements.t -> Lui_elements.t
val flat_toolbar :
  key:string ->
  ?cls:string ->
  ?opacity_signal:float Signal.signal ->
  label:string -> Lui_elements.toolbar_el list -> Lui_elements.t
val alert_dialog_overlay :
  key:string -> Lui_elements.t list -> Lui_elements.t
val alert_dialog_content :
  key:string ->
  data_attrs:(string * string) list -> Lui_elements.t list -> Lui_elements.t
val alert_dialog_header :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val alert_dialog_main_content :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val alert_dialog_footer :
  key:string ->
  Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
val calendar_grid :
  week_starts_on:int ->
  month_label:(year:int -> month:int -> string) ->
  day_label:(today:bool -> year:int -> month:int -> day:int -> string) ->
  year:int ->
  month:int ->
  day:int option ->
  tab_day:int ->
  on_navigate:(int -> int -> int -> unit) ->
  on_pick:(int -> int -> int -> unit) -> Lui_elements.t
val calendar_header :
  clear:Lui_elements.t option ->
  previous:Lui_elements.t ->
  next:Lui_elements.t ->
  month:Lui_elements.t -> year:Lui_elements.t -> Lui_elements.t
val calendar_nav_button :
  id:string ->
  label:string ->
  icon:Lui_elements.icon ->
  autofocus:bool -> on_press:(unit -> unit) -> Lui_elements.t
type calendar_value = {
  year : int;
  month : int;
  day : int;
  hours : int;
  minutes : int;
}
val civil_calendar :
  ?initial:calendar_value ->
  ?datetime:bool ->
  ?initial_focus_day:bool ->
  ?min_year:int ->
  ?max_year:int ->
  ?on_clear:(unit -> unit) ->
  ?register_flush:((unit -> unit) -> unit) ->
  week_starts_on:int ->
  month_label:(year:int -> month:int -> string) ->
  day_label:(today:bool -> year:int -> month:int -> day:int -> string) ->
  translate:(string -> string) ->
  on_pick:(calendar_value -> unit) -> unit -> Lui_elements.t
val calendar :
  ?initial:Dates.t ->
  ?datetime:bool ->
  ?initial_focus_day:bool ->
  ?on_clear:(unit -> unit) ->
  ?register_flush:((unit -> unit) -> unit) ->
  week_starts_on:int ->
  month_label:(year:int -> month:int -> string) ->
  day_label:(today:bool -> year:int -> month:int -> day:int -> string) ->
  translate:(string -> string) ->
  on_pick:(Dates.t -> unit) -> unit -> Lui_elements.t
val date_picker :
  week_starts_on:int ->
  month_label:(year:int -> month:int -> string) ->
  day_label:(today:bool -> year:int -> month:int -> day:int -> string) ->
  translate:(string -> string) -> on_pick:(Dates.t -> unit) -> Lui_elements.t
val calendar_month_names : (string -> string) -> string array
