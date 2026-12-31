module E = Edit_runs
type units = Block_document.units = Bytes | U16
val cp_len : units -> string -> int -> int
val decode_cp : units -> string -> int -> int
val prev_cp : units -> string -> int -> int
val next_off : units -> string -> int -> int
val caret_positions : units -> string -> int -> int Seq.t
val next_caret_off : units -> string -> int -> int
val prev_off : units -> string -> int -> int
val clamp_caret : units -> string -> int -> int
type cp_class = Space | Word | Punct
val word_bounds :
  ?segment:(string -> int -> int * int) -> units -> string -> int -> int * int
type t = {
  source : string;
  document : Block_document.t;
  stops : int array option ref;
  version : int;
  runs : E.run list;
  markup : bool;
  units : units;
  caret : int;
  folded_entry : bool;
  caret_upstream : bool;
  anchor : int option;
  pending_closer : Block_pairs.pending;
  pointer_anchor_upstream : bool option;
  composition : (int * int) option;
  composition_text : string;
  lines : (int * int) list;
  vertical_goal_x : int option;
  dirty : (int * int * int) option;
}
val lines_of_source : string -> (int * int) list
val is_uuid_tag : string -> bool
val is_block_ref : E.run -> bool
val snap_ref : t -> int -> forward:bool -> int
val create : ?markup:bool -> ?units:units -> string -> t
val set_markup : t -> bool -> t
val offset_of_utf16 : t -> int -> int option
val set_source : t -> string -> t
val selection_range : t -> (int * int) option
val has_selection : t -> bool
val shared_line_end : 'a -> ('a * 'a) list -> bool
val set_lines : t -> (int * int) list -> t
val caret_line : t -> int
val first_line : t -> bool
val last_line : t -> bool
val line_bounds_at : t -> int -> int * int
val line_bounds : t -> int * int
val delim_shown : t -> E.run -> bool
val at_read_hit : t -> t
val atomic_expanded : t -> E.run -> bool
val pointer_offset : ?extend:bool -> t -> int -> int
val revealed_delims : t -> E.run list
val shape : t -> string
val close_reference : t -> int -> t
val complete_block : t -> string -> caret:int -> t
val complete : t -> int -> int -> string -> back:int -> t
val fullwidth_opener : t -> string -> string option
val type_text : popup:bool -> t -> string -> t
val run_command : string -> t -> t
val splice : t -> int -> int -> string -> t
val insert_text : t -> string -> t
val atomic_ending_at : t -> int -> E.run option
val atomic_starting_at : t -> int -> E.run option
val delete_span : t -> int -> int -> t
val delete_backward : t -> t
val delete_forward : t -> t
val delete_word_backward : ?separate_line_endings:bool -> t -> t
val delete_word_forward : ?to_next_word_start:bool -> t -> t
type dir =
    Left
  | Right
  | Up
  | Down
  | Home
  | End
  | Doc_start
  | Doc_end
  | Word_left
  | Word_left_in_line
  | Word_right
  | Next_word_start
val clear_vertical_goal : t -> t
val set_vertical_goal : t -> int -> t
val move : ?keep_end_row:bool -> t -> dir -> extend:bool -> t
val select :
  ?upstream:bool ->
  ?pointer_selection:bool -> t -> anchor:int -> focus:int -> t
val select_all : t -> t
val normalize_fullwidth_ref : insert_end:int -> t -> t
val composing : t -> bool
val composition_range : t -> (int * int) option
val composition_begin : t -> int -> t
val composition_update : t -> text:string -> t
val composition_commit : t -> string -> t
val composition_cancel : t -> t
val display_model : t -> t
type key_event = {
  key : string;
  shift : bool;
  alt : bool;
  meta : bool;
  ctrl : bool;
  synthetic : bool;
}
val key_ev :
  ?shift:bool ->
  ?alt:bool ->
  ?meta:bool -> ?ctrl:bool -> ?synthetic:bool -> string -> key_event
type delete_kind =
    D_backward
  | D_forward
  | D_word_backward
  | D_word_forward
  | D_selection
type edit_action =
    Pass
  | Caret_move of dir
  | Select_move of dir
  | Select_all
  | Clear_selection
  | Delete of delete_kind
  | Insert_text of string
  | SplitBlock
  | Merge_prev
  | Indent
  | Outdent
  | Cancel
val apply : t -> edit_action -> t
val handle_key : t -> key_event -> t * edit_action
