module W = Wire
val composition_active : Ui_services.ev -> bool
val on_native_event :
  String.t -> name:string -> value:string option -> key:string option -> unit
val calc_results_in_tree : unit -> bool
val update_calc : 'a -> unit
val install : unit -> unit
val copy_button : instance_key:string -> unit
val language_label : string -> string
val open_lang_picker : string -> unit
val configured_line_wrapping_in_model : Model.t -> lang:string -> bool
val set_line_wrap_override : string -> bool -> unit
val attach_file_editor : on_change:'a -> on_commit:'b -> unit -> unit -> unit
