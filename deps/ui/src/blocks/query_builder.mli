module B = Views_builder
module W = Wire
type state = {
  tree : B.clause;
  refs : (string, string) Hashtbl.t;
  properties : (string, W.t) Hashtbl.t;
  saving : bool;
}
val block_el : string -> Model.block -> Lui_elements.t
