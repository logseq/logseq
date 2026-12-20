module S = Cmdk_state
module Find_in_page :
  sig
    type state =
      Cmdk_state.Find_in_page.state = {
      query : string;
      match_case : bool;
      total : int;
      current : int;
      revision : int;
      composing : bool;
    }
    type action =
      Cmdk_state.Find_in_page.action =
        Query of string
      | Match_case of bool
      | Results of { revision : int; total : int; }
      | Previous
      | Next
      | Clear
      | Close
      | Composing of bool
    val initial : state
    val invalidate : state -> state
    val update : state -> action -> state
    val key_action : state -> shift:bool -> string -> action option
    val navigation_button :
      key:string ->
      icon:string ->
      label:string ->
      state:state Signal.signal ->
      dispatch:('a -> unit) -> 'a -> Lui_elements.general Lui_elements.el
    val view :
      i18n:(string -> string) ->
      state:state Signal.signal ->
      dispatch:(action -> unit) ->
      unit -> [< `general | `tree_item ] Lui_elements.el
  end
module Svs = Cmdk_services
val scroller_class : string
type sc_group = Sc_combo of string list | Sc_single of string
val keycap :
  Svs.t -> string -> boxed:bool -> glow:bool -> string -> Lui_elements.t
val str_normalize : Svs.t -> string -> string
val hl_span :
  ?single_line:bool ->
  string -> S.item Signal.signal -> (S.item -> string) -> Lui_elements.t
val badge_el : ?compact:bool -> Svs.t -> string -> Lui_elements.t
val shortcut_slot : Svs.t -> S.item Signal.signal -> Lui_elements.t
val item_row : Svs.t -> S.t -> S.item Signal.signal -> Lui_elements.t
val gid_label : Svs.t -> S.group_id -> string
val group_header : Svs.t -> S.t -> S.group -> Lui_elements.t
val hints : Svs.t -> S.t -> Lui_elements.t
type sidebar_instance = {
  owner : string;
  state : S.t;
  title_query : string Signal.state;
  mutable committed_query : string;
}
val sidebar_title_query : sidebar_instance -> string Signal.signal
val sidebar :
  commit_query:(string -> unit) -> sidebar_instance -> Lui_elements.t
val handle_keydown : S.t -> Svs.key_ev -> Svs.key_answer
val make_sidebar :
  services:(string -> S.Svs.t) ->
  query:string Signal.signal ->
  is_collapsed:(unit -> bool) -> Lui_ui.ui_context -> sidebar_instance
val handle_click : S.t -> Svs.click_ev -> unit
val modal_shell : Svs.t -> S.t -> Lui_elements.t
val render : services:Svs.t -> 'a Signal.signal -> Lui_elements.t
val display_spaces : string -> string
