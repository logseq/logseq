module V = Views_state
module W = Wire
module Wr = Views_wire
module I = I18n
module P = Views_popup
module Db = Views_db
type t = Lui_elements.t
type barg = { a_dsl : string; a_disp : string; }
type clause =
    COp of string * clause list
  | CItem of string * barg list
  | CText of string
  | CInvalid of string
type editor = {
  key : string;
  disabled : bool;
  active : unit -> bool;
  ref_title : string -> string option;
  property_title : string -> string option;
  choice : string -> string -> W.t option;
  remember_ref : string -> string -> unit;
  save : clause -> unit;
}
val is_op : string -> bool
val to_dsl : clause -> string
val tree_to_dsl : clause -> string
val unwrap : string -> string
val arg_of_wire : W.t -> barg
val clause_of_wire : W.t -> clause option
val tree_of_src : string -> clause
val property_idents : clause -> string list
val append_at : clause -> int list -> clause -> clause
val remove_at : clause -> int list -> clause
val replace_at : clause -> int list -> clause -> clause
val get_at : clause -> int list -> clause option
val wrap_op : clause -> int list -> string -> clause
val strip_ref : string -> string
val choice : (string, W.t) Hashtbl.t -> string -> string -> W.t option
val relative_day : ?now:Dates.t -> string -> Dates.t option
val between_picker :
  editor -> tree:clause ref -> loc:int list -> anchor:P.U.el -> unit
val full_text_picker :
  editor -> tree:clause ref -> loc:int list -> anchor:P.U.el -> unit
val item_label : string -> string
val picker :
  editor -> tree:clause ref -> loc:int list -> anchor:P.U.el -> unit
val clause_el : editor -> tree:clause ref -> loc:int list -> clause -> t
val editor_el : editor -> tree:clause ref -> t
val editor_of_inst : V.inst -> active:(unit -> bool) -> editor
val builder_el : V.inst -> tree:clause ref -> active:(unit -> bool) -> t
val tree_for : V.inst -> clause ref
val drop_tree : V.inst -> unit
