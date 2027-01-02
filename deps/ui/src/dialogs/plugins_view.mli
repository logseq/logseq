val webview_section_hook : (key:string -> Lui_elements.t) option ref
val search_input : key:string -> string Signal.state -> Lui_elements.t
val contribution : Lui_elements.t
val options_menu :
  key:string ->
  icon:string ->
  label:string ->
  state:'a Signal.state ->
  ('a * string) list -> Lui_elements.general Lui_elements.el
val report_body :
  Model.t Signal.signal -> [< `general | `tree_item ] Lui_elements.el
val logs_body : Model.t Signal.signal -> Lui_elements.t
type package_stat
val market_card :
  stat:package_stat option ->
  search_st:string Signal.state -> Js.Json.t -> Lui_elements.t
val installed_panel :
  key:string -> search_st:string Signal.state -> cat_st:string Signal.state -> Lui_elements.t
type market_filter = All | Installed | Not_installed
type market_sort = Popular | Downloads | Stars | Title | Supports_db | Added
val body : Model.t Signal.signal -> Lui_elements.t
val settings_plugins : unit -> (Js.Dict.key * String.t) list
val open_settings : ?browse:bool -> string -> unit
val settings_body : Model.t Signal.signal -> Lui_elements.t
val switch_btn : checked:bool -> on_toggle:(bool -> unit) -> Lui_elements.t
