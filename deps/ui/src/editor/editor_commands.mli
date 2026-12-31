module P = Lui_protocol
module S = Editor_state
module A = Editor_actions
module Ops = Outliner_ops
module W = Wire
val sv : string -> P.wire_value
val iv : int -> P.wire_value
val fv : float -> P.wire_value
type popup_kind =
    Cal_insert of string
  | Cal_prop of string * string
  | Link_form of { image : bool; url : string; label : string; }
type repeat = {
  prop_id : int;
  repeated : bool;
  freq : int;
  unit_id : int;
  unit_choices : (int * string * string) list;
  rtype_id : int;
  rtype_choices : (int * string * string) list;
  when_id : int;
  when_choices : (int * string * string) list;
}
type popup_menu = {
  mx : float;
  my : float;
  mclass : string;
  mitems : (string * (unit -> unit)) list;
}
type popup = {
  kind : popup_kind;
  configured : Popups_state.configured_checkpoint option;
  session : unit ref;
  uuid : string;
  from : int;
  cy : int;
  cm : int;
  cd : int;
  hour : int;
  tmin : int;
  anchor : Editor_sink.popup_anchor option;
  menu : popup_menu option;
  rpt : repeat option;
}
val active : popup option ref
val popup_vs : popup option Signal.state option ref
val update_p : (popup -> popup) -> unit
val commit_cal : popup -> unit
val nav_month : int -> unit
val close_menu : unit -> unit
val measure_menu_offsets :
  is_current:(unit -> bool) ->
  Ui_services.el -> Ui_services.el -> (float -> float -> unit) -> unit
val submit_link : popup -> unit
val popup_view : Lui_elements.general Lui_elements.el
val open_cal :
  ?configured:Popups_state.configured_checkpoint ->
  popup_kind -> string -> int -> unit
val open_link_form :
  ?configured:Popups_state.configured_checkpoint ->
  bool -> string -> int -> unit
val popup_key :
  key:string -> shift:bool ->
  inside:(unit -> bool) -> prevent_default:(unit -> unit) -> bool
val click_guard : unit -> bool
val cycle_todo : string -> unit
val toggle_own_list : String.t -> int -> unit
val upsert_type_block :
  ?lang:string -> ?exit:bool -> caret:int -> string -> string -> unit
val run_editor_cmd : String.t -> string -> int -> int -> unit
val on_command : Ui_services.ev -> unit
val install : unit -> unit
