module D = Web_dom
module S = Editor_state
module A = Editor_actions
module Ops = Outliner_ops
type cm_module
type t
external destroy : t -> unit = "destroy" [@@mel.send]
external apply_options : t -> Js.Json.t -> unit = "applyOptions" [@@mel.send]
external refresh : t -> unit = "refresh" [@@mel.send]
external get_wrapper : t -> D.el = "getWrapperElement" [@@mel.send]
external window_obj : Js.Json.t = "window"
  [@@mel.scope "globalThis"]
val on_native_event : 'a -> name:string -> value:'b option -> key:'c -> unit
val focused_client : D.el -> bool
val set_controlled_value : string -> string -> unit
val configured_line_wrapping_in_model : Model.t -> lang:string -> bool
val core_load : unit Js.Promise.t lazy_t
type editor_options = {
  line_wrapping : bool;
  line_numbers : bool;
  read_only : bool;
  auto_close_brackets : bool;
  match_brackets : bool;
  style_active_line : bool;
  tab_size : int;
  indent_unit : int;
}
type composition = { mutable cancelled : bool; }
type block_instance = {
  uuid : string;
  cm : t;
  mutable committed : string;
  mutable composition : composition option;
  mutable composition_live : bool;
  mutable synchronizing : bool;
  mutable listeners : (D.el * string * (D.ev -> unit) * bool) list;
  mutable lang : string;
  mutable surface_read_only : bool;
  ignore_user_read_only : bool;
  mutable line_wrap_override : bool option;
  mutable options : editor_options;
}
type file_owner = {
  mutable file_live : bool;
  mutable file_editor : block_instance option;
}
val register_composition_source : (unit -> bool) -> unit -> unit
val composition_active : Ui_services.ev -> bool
val calc_results_in_tree : unit -> bool
val set_read_only : string -> bool -> unit
val set_language : string -> string -> unit
val mount_async :
  ?query:(string -> unit) * (unit -> unit) ->
  instance_key:string -> string -> D.el -> unit
val unmount : string -> unit
val set_line_wrap_override : string -> bool -> unit
val open_lang_picker : string -> unit
val copy_button : string -> unit
val attach_file_editor :
  on_change:(string -> unit) ->
  on_commit:(string -> unit) -> unit -> unit -> unit
val install : unit -> unit
val update_calc : t -> unit
