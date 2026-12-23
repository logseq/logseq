module Svs = Cmdk_services
type env = {
  random : unit -> float;
  normalize : string -> string;
  first_url : string -> string option;
  publishing : unit -> bool;
  is_mac : unit -> bool;
  dev_build : unit -> bool;
  console_error : string -> exn -> unit;
  task_of : 'a. 'a Js.Promise.t -> 'a Ui_task.t;
  commands_desktop : bool;
  installed_themes : unit -> Wire.t list;
  selected_theme_url : unit -> string option;
  select_theme : Wire.t -> unit;
  install_keydown : Signal.scope -> (Svs.key_ev -> Svs.key_answer) -> unit;
  editor_command : string -> unit;
  cycle_todo : string list -> unit;
  sidebar_scroller_selector : string;
}
val route_page : unit -> string option
val editing_target_of : Editor_state.editing -> Svs.editor_target
val services_with_env : env -> ?root:string -> unit -> Svs.t
