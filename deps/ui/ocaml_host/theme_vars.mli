module J = Yojson.Safe
val mode : Lui_theme.mode ref
val code_uses_radix : bool ref
val generation : int ref
val substitute : (string -> string option) -> string -> string option
type resolution =
  Ui_theme_vars.resolution =
    Visiting
  | Resolved of string option
val resolve_layers :
  root:(string * string) list ->
  body:(string * string) list ->
  application:(string * string) list ->
  overrides:(string * string) list -> (string, string) Hashtbl.t
val set_dark : bool -> unit
val current_dark : unit -> bool
val set_accent : string -> unit
val set_var : string -> string -> unit
val install_snapshot : string -> unit
val resolve_value : string -> string option
val color_of : string -> Lui_theme.color option
val count_of_mode : Lui_theme.mode -> int
val compute : parent:(string, string) Hashtbl.t -> (string * string) list -> (string, string) Hashtbl.t
val light_overrides : (string, string) Hashtbl.t
val rebuild : Lui_theme.mode -> unit
val vars_of_mode : Lui_theme.mode -> (string, string) Hashtbl.t
val accent : string ref
val light_vars : (string, string) Hashtbl.t
val dark_vars : (string, string) Hashtbl.t
val dark_overrides : (string, string) Hashtbl.t
