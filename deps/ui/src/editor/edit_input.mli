type rect = { x : int; y : int; w : int; h : int; }
type frame = { caret : rect option; selection : rect list; }
val empty_frame : frame
type conduit = {
  caret_rect : ?upstream:bool -> int -> rect option;
  selection_rects : int * int -> rect list;
  offset_at : x:int -> y:int -> int option;
  line_ranges : unit -> (int * int) list;
  async_measurement : bool;
  set_input_focus : bool -> unit;
}
val no_conduit : conduit
type route = {
  split_block : unit -> unit;
  merge_prev : unit -> unit;
  indent : unit -> unit;
  outdent : unit -> unit;
  cancel : unit -> unit;
  focused : bool -> unit;
  menu : string -> unit;
}
val no_route : route
type comp_state = Comp_start | Comp_update | Comp_end | Comp_cancel
type delete_kind =
    Del_backward
  | Del_forward
  | Del_word_backward
  | Del_word_backward_with_line_stops
  | Del_word_forward
  | Del_to_next_word_start
  | Del_line_backward
  | Del_line_forward
  | Del_selection
type event =
    Key of Edit_model.key_event * bool
  | Insert of string
  | Delete of delete_kind
  | Composition of comp_state * string
  | Focus
  | Blur
  | Pointer of { offset : int; extend : bool; upstream : bool; }
  | Dblclick of int * int
  | Menu of string
val decode :
  string -> Lui_protocol.wire_value Lui_protocol.String_map.t -> event option
val vertical :
  ?by_paragraph:bool ->
  conduit:conduit ->
  extend:bool -> Edit_model.t -> Edit_model.dir -> Edit_model.t
val word_segmenter : (string -> int -> int * int) option ref
val handle :
  route:route -> conduit:conduit -> Edit_model.t -> event -> Edit_model.t
val measure : conduit -> Edit_model.t -> frame
