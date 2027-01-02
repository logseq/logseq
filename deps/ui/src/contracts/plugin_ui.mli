type length = Px of int | Fraction of float | Hug
type color = string
type text_style = {
  size : float option;
  weight : int option;
  line_height : float option;
  color : color option;
  mono : bool;
  align : string option;
  strikethrough : bool;
  max_lines : int option;
  white_space : string option;
  ellipsis : bool;
}
type overlay_alignment =
    Top_leading
  | Top
  | Top_trailing
  | Leading
  | Center
  | Trailing
  | Bottom_leading
  | Bottom
  | Bottom_trailing
type callback_ref = int
type action_tone = Accent | Danger | Warning | Info | Success
val action_tone : string -> action_tone option
val tone_name : action_tone -> string
type button_variant = Default | Primary | Secondary | Outline | Ghost | Destructive | Toned of action_tone
type media_kind = Audio_media | Video_media
type canvas_cursor = Pencil_cursor
type container_cursor = [ `default | `pointer | `text ]
type path_command =
    Move_to of { x : float; y : float; }
  | Line_to of { x : float; y : float; }
  | Cubic_to of { x1 : float; y1 : float; x2 : float; y2 : float; x : float;
      y : float;
    }
  | Close
type paint_shape =
    Shape_circle of { cx : float; cy : float; r : float; fill : color option;
      stroke : color option; stroke_width : float;
    }
  | Shape_rect of { x : float; y : float; width : float; height : float;
      radius : float; fill : color option; stroke : color option;
      stroke_width : float;
    }
  | Shape_line of { x1 : float; y1 : float; x2 : float; y2 : float;
      stroke : color; stroke_width : float;
    }
  | Shape_path of { commands : path_command array; fill : color option;
      stroke : color option; stroke_width : float;
    }
type navigation_item = { id : string; label : string; icon : string option }
type navigation_action = { action_label : string; action_icon : string; action_slot : callback_ref }
type navigation_kind = Shortcut_dock | Tab_list
type navigation = {
  kind : navigation_kind;
  items : navigation_item list;
  selected : string option;
  heading : string option;
  heading_actions : navigation_action list;
  empty_label : string option;
  on_select : callback_ref;
  on_close : callback_ref option;
  on_reorder : callback_ref option;
}
type select_option = {
  opt_value : string;
  opt_label : string;
  opt_icon : string option;
  opt_disabled : bool;
}
type popover_side = Popover_above | Popover_below | Popover_left | Popover_right
type popover_align = Popover_start | Popover_center | Popover_end
type split_sizing = Split_fraction of float | Split_first_width of int

type node =
    Keyed of { key : string; child : node; }
  | Text of { content : string; style : text_style; }
  | Navigation of navigation
  | Button of { label : string; on_press : callback_ref;
      on_navigate : callback_ref option;
      navigation_target : bool;
      variant : button_variant; icon : string option; children : node array;
    }
  | Text_input of { search : bool; multiline : bool; value : string; placeholder : string;
      on_change : callback_ref; on_submit : callback_ref option;
    }
  | Checkbox of { checked : bool; label : string; on_toggle : callback_ref; }
  | Date_picker of { value : string option; include_time : bool;
      on_pick : callback_ref; on_clear : callback_ref option;
    }
  | Select of {
      value : string option;
      placeholder : string;
      label : string option;
      disabled : bool;
      options : select_option array;
      on_change : callback_ref;
    }
  | Popover of {
      open_ : bool;
      side : popover_side;
      align : popover_align;
      offset : float;
      trigger : node;
      content : node;
      on_dismiss : callback_ref;
    }
  | Split of {
      sizing : split_sizing;
      gap : int;
      label : string option;
      first : node;
      second : node;
      on_resize : callback_ref option;
    }
  | Link of { label : string; url_target : string; }
  | Image of { image_source : string; image_allow_private : bool;
      alt : string; width : int option; height : int option;
      min_width : int option; min_height : int option;
      max_width : int option; max_height : int option;
    }
  | Media of { media_kind : media_kind; media_source : string;
      media_allow_private : bool; width : int option; height : int option;
    }
  | Math of { tex : string; display : bool; color : color option;
      font_size : float option;
    }
  | Circle of { diameter : int; fill : color; stroke : color option;
      stroke_width : float;
    }
  | Slider of { value : float; label : string; on_change : callback_ref; }
  | Overlay of { alignment : overlay_alignment; children : node array; }
  | Aligned of { alignment : overlay_alignment; child : node; }
  | Hoverable of { child : node; opacity : float; on_hover : callback_ref; }
  | Column of { layout : string option; gap : int; padding : int; padding_horizontal : int option;
      padding_vertical : int option; main : string option;
      cross : string option; background : color option;
      border_color : color option; border_width : int; corner_radius : int;
      shadow : bool;
      hover_background : color option; hover_border_color : color option;
      hover_opacity : float option; pressed_background : color option;
      pressed_opacity : float option; cursor : container_cursor option;
      width : int option; min_width : int option; max_width : int option;
      height : int option; min_height : int option; max_height : int option;
      width_viewport : float option; height_viewport : float option;
      grow : float option; shrink : float option; flex_basis : int option;
      on_press : callback_ref option;
      on_context_menu : callback_ref option;
      children : node array;
    }
  | Row of { gap : int; padding : int; padding_horizontal : int option;
      padding_vertical : int option; main : string option;
      cross : string option; background : color option;
      border_color : color option; border_width : int; corner_radius : int;
      shadow : bool;
      hover_background : color option; hover_border_color : color option;
      hover_opacity : float option; pressed_background : color option;
      pressed_opacity : float option; cursor : container_cursor option;
      width : int option; min_width : int option; max_width : int option;
      height : int option; min_height : int option; max_height : int option;
      width_viewport : float option; height_viewport : float option;
      grow : float option; shrink : float option; flex_basis : int option;
      flex_wrap : bool;
      on_press : callback_ref option;
      on_context_menu : callback_ref option;
      children : node array;
    }
  | Grid of { columns : int; gap : int; padding : int;
      cross : string option; min_width : int option; min_height : int option;
      grow : float option; children : node array;
    }
  | Scroll of { child : node; viewport : ([ `Start | `End ] * int) option; orientation : scroll_orientation; }
  | Divider
  | Spacer of { size : length; }
  | Progress of { value : float; }
  | Block of { uuid : string; editable : bool; }
  | Rich_text of { runs : inline_run array; }
  | Drop_target of drag_target
  | Drag_source of drag_source
  | Canvas of { children : canvas_child array; background : color option;
      offset_x : float; offset_y : float; scale : float; pan_enabled : bool;
      zoom_enabled : bool; cursor : canvas_cursor option;
      on_pointer : callback_ref option; on_wheel : callback_ref option;
      on_viewport : callback_ref option; on_measure : callback_ref option;
    }
and canvas_child =
    Canvas_node of { key : string; x : float; y : float; measure : bool;
      child : node;
    }
  | Canvas_path of { key : string; x : float; y : float;
      commands : path_command array; stroke : color; stroke_width : float;
    }
  | Canvas_layer of { key : string; x : float; y : float;
      shapes : paint_shape array;
    }
and scroll_orientation = Scroll_vertical | Scroll_horizontal
and drag_target = {
  target_key : string;
  target_group : string;
  target_child : node;
}
and drag_source = {
  source_key : string;
  source_group : string;
  activation_delay_ms : int;
  activation_tolerance_px : int;
  source_child : node;
  on_drag_start : callback_ref option;
  on_drag_over : callback_ref option;
  on_drop : callback_ref option;
  on_drag_cancel : callback_ref option;
}
and inline_target =
    Inline_external of string
  | Inline_page of string
  | Inline_block of string
and inline_run =
    Inline_text of { text : string; bold : bool; italic : bool;
      strikethrough : bool; background : color option;
    }
  | Inline_link of { text : string; badge : bool; target : inline_target; }
  | Inline_image of { url : string; alt : string; width : int option;
      height : int option; allow_private : bool;
    }
type error =
    Not_an_object
  | Unknown_node_type of string
  | Unknown_keys of string list
  | Invalid_field of string
  | Invalid_callback
  | Invalid_color of string
  | Invalid_length
  | Invalid_url
  | Resource_limit
val semantic_colors : string list
val valid_color : string -> bool
val error_name : error -> string
val min_date_picker_year : int
val max_date_picker_year : int
val parse_date_picker_value :
  include_time:bool -> string -> (int * int * int * int * int) option
val valid_date_picker_value : include_time:bool -> string -> bool
val decode : Json.t -> (node, error) result
val node_key : node -> string option
val unwrap_keyed : node -> node
val callbacks : node -> callback_ref list
