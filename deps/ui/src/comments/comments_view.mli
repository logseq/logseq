module I = I18n
module Ops = Outliner_ops
module P = Ui_components.Prop
type area_st = {
  targets_open : bool;
  editing : (string * string) option;
  target_titles : (string * string) list option;
}
type reaction_refresh_entry = {
  reaction_refresh_id : int;
  reaction_refresh_load : unit -> unit;
  reaction_refresh_detailed : bool ref;
}
val toggle_reaction : string -> string -> unit
val reaction_summary_of_block :
  Model.block -> (String.t * int * bool * string list) list
val reactions_el :
  ?initial_reactions:(string * int * bool * String.t list) list ->
  ?load_initially:bool -> string -> Lui_elements.t
val area_el :
  ?scope:string -> ?read_only:bool -> Model.block Signal.signal -> Lui_elements.t
