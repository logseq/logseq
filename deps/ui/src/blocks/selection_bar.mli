module S = Editor_state
module Uc = Ui_components
module D = Properties_data
type parent_state =
    Pending
  | Invalid of string
  | Unsupported_scope of string
  | Ready of string
val view : ?panes:bool -> model:Model.t Signal.signal -> unit -> Lui_elements.t
val child_layer_open : unit -> bool
