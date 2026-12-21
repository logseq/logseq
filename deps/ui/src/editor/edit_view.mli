type rect = Edit_input.rect
type frame = Edit_input.frame
val own : Lui_ui.ui_context -> 'a Signal.signal -> 'a Signal.signal
type frag_kind = Frag_plain | Frag_delim | Frag_pill | Frag_raw
type frag = {
  idx : int;
  start_off : int;
  end_off : int;
  kind : frag_kind;
  cls : string;
  text : string;
  display : string;
  shown : bool;
  opening : bool;
  code_padding : (int * int) option;
}
type line = { lidx : int; lo : int; hi : int; frags : frag list; }
val lines_of : Edit_model.t -> line list
type line_cache = {
  mutable lc_model : Edit_model.t option;
  mutable lc_lines : line list;
}
val line_cache : unit -> line_cache
val reveal_dirty : Edit_model.t -> Edit_model.t -> int list
val lines_step : line_cache -> Edit_model.t -> line list
val runs_prop_of : line list -> string
type caret_observer = {
  token : unit ref;
  block_id : string;
  frame : frame Signal.signal;
  scope : Signal.scope;
  input : Edit_input.event -> unit;
  retire : unit -> unit;
}
val notify_caret_input :
  string -> frame Signal.signal -> Edit_input.event -> unit
type standalone_editor = {
  read_model : unit -> Edit_model.t;
  update_model : (Edit_model.t -> Edit_model.t) -> unit;
  refresh_frame : unit -> unit;
  input : Edit_input.event -> unit;
}
val standalone_editor : int -> standalone_editor option
val standalone_for_block : string -> standalone_editor option
val standalone_input : string -> (Edit_input.event -> unit) option
val intercept_standalone_input : (string -> Edit_input.event -> bool) ref
val view_with_scope :
  ?typography:Ui_components.Prop.t list ->
  scope:string option ->
  model:Edit_model.t Signal.signal ->
  frame:frame Signal.signal ->
  block_id:String.t ->
  on_input:(Edit_input.event -> unit) -> cls:string -> unit -> Lui_elements.t
val view :
  model:Edit_model.t Signal.signal ->
  frame:frame Signal.signal ->
  block_id:String.t ->
  on_input:(Edit_input.event -> unit) -> cls:string -> Lui_elements.t
val standalone_view :
  model:Edit_model.t Signal.signal ->
  standalone:standalone_editor ->
  frame:frame Signal.signal ->
  block_id:String.t ->
  on_input:(Edit_input.event -> unit) -> cls:string -> Lui_elements.t
