module T = I18n
module S = Settings_state
module C = Settings_controls
val nav_aside_height : 'a list -> int
val article_min_height : int
val tokens_available : unit -> bool
val search_settings :
  updates:bool ->
  titlebar:bool ->
  cli:bool ->
  (string * string * 'a * 'b) list ->
  Lui_ui.ui_context ->
  Lui_elements.t * string Signal.signal * (unit -> unit) *
  (string -> [< `general | `tree_item ] Lui_elements.el)
val nav_item :
  clear:(unit -> unit) ->
  key:string -> string * string * string * string -> Lui_elements.t
val aside :
  window:bool ->
  items:(string * string * string * string) list ->
  field:Lui_elements.t ->
  clear:(unit -> unit) ->
  viewport:float Signal.signal -> Lui_elements.general Lui_elements.el
val history : unit -> [< `general | `tree_item ] Lui_elements.el
val header :
  items:(string * string * 'a * 'b) list ->
  window:bool -> keymap:bool -> Lui_elements.t
