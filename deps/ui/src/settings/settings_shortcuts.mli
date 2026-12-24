module T = I18n
module S = Settings_state
val keymap_binding :
  key:string ->
  Keymap_data.binding -> [< `general | `tree_item ] Lui_elements.el
val reference_keycap :
  ?key:string ->
  ?data_attrs:(string * string) list ->
  string -> [< `general | `toolbar_item ] Lui_elements.el
val reference_binding :
  key:string ->
  Keymap_data.binding -> [< `general | `toolbar_item ] Lui_elements.el
val shortcut_hint :
  ?render:(key:string -> Keymap_data.binding -> Lui_elements.t) ->
  key:string -> Keymap_data.Command_map.key -> Lui_elements.t
type keymap_model = {
  km_query : string;
  km_filter : Keymap_data.filter;
  km_collapsed : string list;
  km_keys : string list;
  km_recording : bool;
  km_committed : bool;
  km_revision : int;
  km_list_rev : int;
}
val initial_keymap : unit -> keymap_model
val keymap_escape : keymap_model Signal.state -> unit
val keymap_controls :
  ?reference:bool ->
  ?editing:'a option Signal.state ->
  identifier:string ->
  ?on_appear:(unit -> unit) ->
  ?search_identifier:string -> keymap_model Signal.state -> Lui_elements.t
val keymap_row :
  keymap_model Signal.state ->
  (string * string) option Signal.state ->
  key:string -> anchor:string -> Keymap_data.row -> Lui_elements.t
val keymap_pane :
  ?state:keymap_model Signal.state ->
  ?placement:[> `Settings | `Reference | `Standalone ] ->
  unit -> Lui_elements.t
val keymap_label : Keymap_data.row -> string
