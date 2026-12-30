module S = Editor_state
module A = Editor_actions
module P = Views_popup
type session = {
  uuid : string;
  popup_id : int;
  return_scope : string;
  return_cell : string option;
}
val show :
  ?caret:int ->
  ?on_enter:(unit -> unit) ->
  ?inherited_return_cell:string option ->
  ?inherited_return_scope:string ->
  anchor:string -> column_width:int -> Model.block -> unit
