val previous_blank :
  scope:string ->
  Model.block list -> Editor_state.collapse_view -> bool option
val el :
  ?puuid:string ->
  ?scope:string ->
  ?library:bool ->
  ?previous_blank:bool option ->
  ?previous_blank_signal:bool option Signal.signal ->
  flags:(Lui_ui.ui_context -> (bool * bool) Signal.signal) ->
  unit -> Lui_elements.t
