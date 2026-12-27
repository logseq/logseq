type kind = Page | Block
type t = {
  kind : kind;
  uuid : string option;
  title : string;
  blocks : Model.block list;
  page : Model.page option;
}
val of_page : Model.page -> t
val fetch_blocks : Model.page -> Model.page Js.Promise.t
val load : string -> string -> t option Js.Promise.t
val load_page : string -> string -> t option Js.Promise.t
val load_block : string -> string -> t option Js.Promise.t
val refresh : string -> t -> t Js.Promise.t
val same_frame : t -> t -> bool
val affected_by : Wire.t list -> t -> bool
