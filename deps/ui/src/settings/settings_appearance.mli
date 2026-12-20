module T = I18n
module S = Settings_state
module V = Settings_view
module C = Settings_controls
val editor_font_row :
  ?density:Ui_components.form_density -> unit -> Lui_elements.t
val group :
  shortcut_hint:(key:string -> string -> Lui_elements.t) ->
  compact:bool ->
  Lui_ui.ui_context -> [< `general | `tree_item ] Lui_elements.el
val accent_swatch : current:string Signal.signal -> choose:(string -> unit) -> int -> string -> Lui_elements.t
val accent_row : unit -> Lui_elements.t
val color_label : string -> string
val color_names : string list
