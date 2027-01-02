module W = Wire
module J = Js.Json
type panel_bounds = { top : int; width : int; height : int; }
type pager_layout = { top : int; right : int; page_count : int; }
type toolbar_layout = {
  node_id : int;
  positions : (string * (float * float)) list;
  overflow : string list;
}
val toolbar_button_size : int
val pager_width : int
val close_icon_inset : int
val highlight_rgba : string -> int * int * int * int
val toolbar_actions : (string * string) list
val is_toolbar_action_identifier : string -> bool
type finder = {
  draft : string;
  match_case : bool;
  result : (int * int) option;
  return_focus : int option;
}
type bookmark = {
  title : string;
  destination : (int * float * float * float option) option;
  children : bookmark list;
}
type outline = {
  bookmarks : bookmark list;
  highlights_tab : bool;
  active_highlight : string option;
  return_focus : int option;
}
type panel =
    Closed
  | Finder of panel_bounds * finder
  | Outline of panel_bounds * outline
  | Settings of panel_bounds * int option
type view = {
  asset : Model.pdf_asset;
  path : string;
  repo : string;
  instance : int;
  hls : Model.hl list;
  image_paths : (string * string) list;
  page : int;
  page_request : int;
  pager_layout : pager_layout option;
  toolbar_layout : toolbar_layout option;
  scale : string;
  ref_hl : (string * int) option;
  panel : panel;
  command : (int * J.t) option;
  rev : int;
}
val asset_signal : Lui_ui.ui_context -> Model.pdf_asset option Signal.signal
val close_viewer : unit -> unit
val popout_mode : unit -> bool
val inline_workspace_width : float -> float
val await_writes : unit -> unit Js.Promise.t
val tab_view : string -> Lui_elements.t
val container_el :
  key:string -> id:string -> toolbar_left:int Signal.signal -> Lui_elements.t
val install : unit -> unit
val page_entry : page_count:int -> string -> int option
val prepare_document : (string -> string option -> [ `Ready | `Password | `Unavailable ]) ref
val forget_unlocked : (string -> on_release:(unit -> unit) -> unit) ref
val activate_toolbar_action : (node_id:int -> instance:int -> trigger:int -> string -> unit) ref
val empty_finder : finder
val search_view : view -> previous:bool -> toggle_case:bool -> view
val set_find_draft : string -> view -> view
val jstr : J.t -> string -> string option
