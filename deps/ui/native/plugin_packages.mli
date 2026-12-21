type loaded =
    Command of Plugin_host.command_plugin
  | Read of Plugin_host.read_plugin
  | Theme
type package = {
  mutable manifest : Plugin_manifest.t;
  mutable dir : string;
  mutable loaded : loaded option;
  mutable load_error : string option;
  mutable attempted_stamp : (float * int) option;
}
type scan_error = { scan_dir : string; scan_error : string; }
type preferences = {
  pref_disabled : string list;
  pref_active_theme : string option;
}
val theme_changed : (unit -> unit) ref
val refresh_active_theme : unit -> unit
val autoload : unit -> (string * string) list Ui_task.t
val check_reload : unit -> (string * string) list Ui_task.t
val install_from_url : string -> (string, string) result Ui_task.t
type info = {
  info_id : string;
  info_name : string;
  info_version : string;
  info_description : string;
  info_author : string;
  info_capabilities : string list;
  info_loaded : bool;
  info_disabled : bool;
  info_error : string option;
}
val info_of_package : string list -> package -> info
val find : string -> package option
val install_files : theme_text:string option -> manifest_text:string -> main_text:string -> (string, string) result
val scan : unit -> package list
val scan_errors : scan_error list ref
val load_package : package -> (unit, string) result Ui_task.t
val uninstall : string -> unit
val set_disabled : string -> bool -> unit
val prefs_path : unit -> string
val plugins_dir : unit -> string
val packages : (string, package) Hashtbl.t
val write_active_theme_pref : string option -> unit
val active_theme_pref : unit -> string option
val activate_theme : string -> bool
val register_font_files_hook : (string list -> unit) ref
val unregister_font_files_hook : (string list -> unit) ref
