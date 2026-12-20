type shortcut =
  Keymap_data.shortcut =
    Unbound
  | Disabled
  | Binds of string list
type cmd = {
  id : string;
  label : string;
  i18n : bool;
  dev : bool;
  sc : shortcut;
}
val current_table : ?desktop:bool -> unit -> cmd list
val decorate_binding : string -> string
val display : shortcut -> string
