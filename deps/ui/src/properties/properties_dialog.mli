module D = Properties_data
module S = Properties_state
module Sel = Properties_select
module V = Properties_value
module W = Wire
type target = {
  uuid : string;
  uuids : string list;
  db_id : int option;
  is_tag : bool;
  title : string;
}
type phase =
    Prop_select
  | Type_select of string
  | Node_tags of W.t
  | Value_edit of W.t
type placement =
    Centered
  | Point of float * float
  | Anchor_rect of (float * float * float * float)
  | Trigger of string
  | Dialog_trigger of string
type dlg_state = {
  d_target : target;
  d_remove : bool;
  d_placement : placement;
  mutable d_phase : phase;
  mutable d_phase_sig : phase Signal.state option;
  mutable d_flush_time : unit -> unit;
}
val current : dlg_state option ref
val current_on_close : (unit -> unit) ref
val current_sig : dlg_state option Signal.state option ref
val open_scope : Signal.scope option ref
val state_signal : Signal.scheduler -> dlg_state option Signal.state
val close : unit -> unit
val is_open : unit -> bool
val add_empty_text_block : dlg_state -> D.W.t -> unit
val property_chosen : dlg_state -> D.W.t -> unit
val type_select_view : dlg_state -> string -> Lui_elements.t
val date_value_view : dlg_state -> D.W.t -> Lui_elements.t
val value_edit_view : dlg_state -> D.W.t -> Lui_elements.t
val view : Lui_elements.t
val dialog_host_view : Lui_elements.t
val open_at :
  ?on_close:(unit -> unit) ->
  remove:bool -> phase:phase -> placement -> target -> unit
val open_dialog :
  ?on_close:(unit -> unit) ->
  ?remove:bool -> ?phase:phase -> ?anchor:float * float -> target -> unit
val trigger :
  key:string ->
  ?margin_left:int ->
  ?hosted_in_dialog:bool ->
  remove:bool ->
  target:(unit -> target option) ->
  ((unit -> unit) -> Lui_elements.t) -> Lui_elements.t
val open_for_anchor_el :
  ?on_close:(unit -> unit) ->
  ?remove:bool -> ?phase:phase -> Ui_services.el -> target -> unit
val open_for_block_with_property :
  ?context_revision:(unit -> int option) ->
  ?scope:Signal.scope ->
  ?view_parent:string option Signal.signal ->
  ?on_close:(unit -> unit) ->
  ?placement:placement -> uuids:string list -> string -> ident:string -> unit
val open_for_block : string -> unit
val open_for_current : unit -> unit
val ident_of : W.t -> string
