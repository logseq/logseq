val register_read_import_file : (string -> Wire.t Js.Promise.t) -> unit
val handle : Wire.t -> unit
val pw_input :
  ?height:int ->
  ?label:string ->
  Lui_ui.ui_context ->
  key:string ->
  placeholder:string ->
  autofocus:bool ->
  value:string Signal.state -> on_enter:(unit -> unit) -> Lui_elements.t
val view : Dialogs_state.ui_request -> Lui_elements.t
