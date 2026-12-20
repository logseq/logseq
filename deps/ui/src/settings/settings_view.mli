module T = I18n
module C = Settings_controls
val current_mode : unit -> string
val last_theme_mode : string ref
module Effective_theme :
  sig
    val st : string Signal.state option ref
    val mount : Lui_ui.ui_context -> string -> unit
    val get_or_init : Signal.scheduler -> string -> string Signal.state
    val ready : unit -> bool
    val state : unit -> string Signal.state
    val value : unit -> string
    val signal : unit -> string Signal.signal
    val set : (string -> string) -> unit
  end
val effective_theme_signal : Signal.scheduler -> string Signal.signal
val apply_theme_dom : string -> unit
val use_mode : string -> unit
val current_lang : unit -> string
val set_language : ?on_error:(unit -> unit) -> string -> unit
val lang_label_for : string -> string
val lang_menu_close : bool Signal.state -> unit
val mode_label : string -> string
val navigate_choice :
  ?columns:int ->
  prefix:string ->
  items:string list ->
  index:int -> choose:(string -> unit) -> Lui_elements.navigation -> unit
val theme_modes_ul :
  st:string Signal.state -> [< `general | `tree_item ] Lui_elements.el
val select_trigger :
  ?key:string ->
  ?width:int ->
  ?height:int ->
  ?container_relative_frame:Lui_elements.frame_axes ->
  ?text:string ->
  ?text_signal:string Signal.signal ->
  ?disabled_signal:bool Signal.signal ->
  label:string -> opened:bool Signal.state -> unit -> Lui_elements.t
val lang_trigger :
  ctx:Lui_ui.ui_context ->
  key:string ->
  height:int ->
  st:string Signal.state -> [< `general | `tree_item ] Lui_elements.el
val body : Model.t Signal.signal -> Lui_elements.t
val toggle_theme : unit -> unit
