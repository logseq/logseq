module W = Wire
module S = String
type 'a capability = Supported of 'a | Unavailable
type host = {
  clipboard_write : string -> unit;
  pick_files : unit -> unit;
  show_file_in_folder : (string -> unit) capability;
  exec_plugin_ctx :
    (uuid:string -> plugin:string -> key:string -> unit) capability;
  report_error : string -> string -> unit;
}
type outcome =
    Handled
  | Unavailable_command of string
  | Unimplemented of string
  | Unknown of string
  | No_target
val installed : host option ref
val install_host : host -> unit
val get_blocks : string -> string list -> W.t list Js.Promise.t
val toggle_numbered_list : string list -> unit
val toggle_long_form : string list -> unit
val cycle_todos : string list -> unit
val run :
  scope:string ->
  command:string ->
  block:Editor_state.String_set.elt option ->
  value:string option ->
  occurrence_id:string option -> occurrence_type:string option -> outcome
