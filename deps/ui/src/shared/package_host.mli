type info = {
  id : string;
  name : string;
  version : string;
  minimum_host : string option;
  capabilities : Plugin_protocol.capability list;
  running : (string * Plugin_protocol.capability list) option;
  description : string;
  author : string;
  is_theme : bool;
  active : bool;
  disabled : bool;
  error : string option;
}
val list_hook : (unit -> info list) ref
val set_disabled_hook : (string -> bool -> unit) ref
val uninstall_hook : (string -> unit) ref
val list : unit -> info list
val set_disabled : string -> bool -> unit
val uninstall : string -> unit
