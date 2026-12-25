val help_trigger : on_press:(unit -> unit) -> unit -> Lui_elements.t
val help_menu :
  close:(unit -> unit) ->
  open_handbook:(unit -> unit) ->
  open_bug_report:(unit -> unit) -> unit -> Lui_elements.t
val open_shortcuts : unit -> unit
val shortcut_help : unit -> Lui_elements.t
