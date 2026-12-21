val kebab : string -> string
val name_ref : string -> Lui_elements.icon
val name_ref_flip_h : string -> Lui_elements.icon
val app_ref_of_id : string -> Lui_elements.icon
val tie_names : string list
val tabler_svg_attrs :
  ?view_box:string ->
  size:float -> filled:bool -> string -> string -> (string * string) list
val is_filled : string -> bool
val svg_of_children :
  ?view_box:string ->
  size:float -> string -> (string * (string * string) list) list -> string
val encode_uri_component : string -> string
val data_uri_of_svg : string -> string
val custom_icons : (string * string) list
val sidebar_page_actions_icon : Lui_elements.icon
val help_list_marker_icon : Lui_elements.icon
val app_icon_svgs :
  ?ext:(string * string) list -> unit -> (string * string) list
val app_icons :
  ?ext:(Lui_protocol.String_map.key * string) list ->
  unit -> string Lui_protocol.String_map.t
type app_icon_asset =
    Uri of string
  | Svg_data of bool * Icon_tabler_data.children
val resolve_app_icon :
  ?ext:(string -> string option) -> unit -> string -> app_icon_asset option
val icon :
  ?key:string -> ?size:float -> ?cls:string -> string -> Lui_elements.t
val raw : ?size:float -> ?cls:string -> string -> Lui_elements.t
val font : string -> Lui_elements.t
val extension_icons : (string * string) list
val status_colors : string -> (string * string) option
val status_icons : (string * string) list
val priority_icons : (string * string) list
