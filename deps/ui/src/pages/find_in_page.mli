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
val update : state -> action -> state
val key_action : state -> shift:bool -> string -> action option
val view :
  state:Cmdk_view.Find_in_page.state Signal.signal ->
  dispatch:(Cmdk_view.Find_in_page.action -> unit) ->
  unit -> [< `general | `tree_item ] Lui_elements.el
