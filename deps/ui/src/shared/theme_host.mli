type info = {
  id : string;
  name : string;
  version : string;
  active : bool;
  disabled : bool;
  error : string option;
  preview : Theme_compile.compiled option;
}
val list_hook : (unit -> info list) ref
val activate_hook : (string -> bool) ref
val clear_hook : (unit -> unit) ref
val list : unit -> info list
val activate : string -> bool
val clear : unit -> unit
