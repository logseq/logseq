module T = I18n
val export_name : string -> string
val export_command : string -> string option -> unit
val show_data : string -> string option -> unit
val export_binary : unit -> unit Js.Promise.t
val export_zip : unit -> unit Js.Promise.t
val export_html : unit -> unit Js.Promise.t
val body : Model.t Signal.signal -> Lui_elements.t
type backup
val folder_sig : backup option Signal.state option ref
