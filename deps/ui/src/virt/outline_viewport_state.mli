module S = Editor_state
type native = {
  owner : Lui_virtual.owner;
  source : Lui_virtual.source;
  navigation : Issued_reveal.t;
  editing : Issued_reveal.t;
}
type mounted_editor = {
  uuid : string;
  scope : string;
  key : string;
  node : int;
  registration : unit ref;
}
type editor_intent = {
  block : string;
  interaction_scope : string;
  row_key : string;
  repository : string option;
  route : Model.route;
  revision : int;
  session : int ref;
  control : int option;
}
type t = {
  native : native option;
  native_windowed : bool;
  model : Model.t Signal.signal;
  projection : Outliner_projection.t Signal.signal;
  rows : Outliner_projection.row list Signal.signal Lazy.t;
  row_count : int Signal.signal;
  editing_target : string Signal.signal;
  hovered_guide : (string * string) option Signal.state;
  navigation_target : string option Signal.state;
  scroll_token : int Signal.state;
  request_scroll : key:string -> int;
  scroll_target : string Signal.signal;
  scroll_completed : (int * string) option Signal.state;
  mutable fling : bool Signal.state option;
  row_roots : (int, unit) Hashtbl.t;
  scroll_targets : (string, unit -> unit) Hashtbl.t;
  window_target : (string -> bool) option ref;
  occurrences : (int, string) Hashtbl.t;
  mounted_editor : mounted_editor option Signal.state;
  alive : bool ref;
  cancel_navigation : (unit -> unit) option ref;
}
val fresh_presentation_id : unit -> int
val scope_of_route : Model.route -> string
val sections : Model.t -> Outliner_projection.section list
val page_pane : Lui_ui.ui_context -> Model.t Signal.signal -> string -> Model.page -> Model.block list Signal.signal -> t
val journal_pane : Lui_ui.ui_context -> Model.t Signal.signal -> string -> t
val create : Lui_ui.ui_context -> Model.t Signal.signal -> t
val owner : t -> Lui_virtual.owner option
val applications : (Lui_runtime.application * t) list ref
val current_rows : Model.t -> Outliner_projection.row list option
val previous_scroller : (string -> unit) option ref
val register_scroll_target :
  t -> Lui_ui.ui_context -> string -> (unit -> unit) -> unit
val register_window_target :
  t -> Lui_ui.ui_context -> (string -> bool) -> unit
val scroll_placeholder : t -> string -> bool
val ensure : Lui_ui.ui_context -> Model.t Signal.signal -> t
val register_rows : Lui_ui.ui_context -> t -> int -> unit
val row_occurrence : t -> key:string -> 'a Lui_elements.el -> Lui_elements.t
val after_attachment : Lui_ui.ui_context -> (unit -> unit) -> unit
val register_editor :
  Lui_ui.ui_context -> node:int -> uuid:String.t -> scope:string -> unit
val set_fling : Lui_ui.ui_context -> bool -> unit
val fling_completion : Lui_ui.ui_context -> bool Signal.signal option
val inside_rows : Lui_ui.ui_context -> int option -> bool
val can_reuse_expansion : Outliner_projection.t -> S.collapse_view -> S.collapse_view -> bool
