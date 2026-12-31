module D = Logseq_el
module Mounted_uuids :
  sig
    type elt = String.t
    type t = Set.Make(String).t
    val empty : t
    val add : elt -> t -> t
    val singleton : elt -> t
    val remove : elt -> t -> t
    val union : t -> t -> t
    val inter : t -> t -> t
    val disjoint : t -> t -> bool
    val diff : t -> t -> t
    val cardinal : t -> int
    val elements : t -> elt list
    val min_elt : t -> elt
    val min_elt_opt : t -> elt option
    val max_elt : t -> elt
    val max_elt_opt : t -> elt option
    val choose : t -> elt
    val choose_opt : t -> elt option
    val find : elt -> t -> elt
    val find_opt : elt -> t -> elt option
    val find_first : (elt -> bool) -> t -> elt
    val find_first_opt : (elt -> bool) -> t -> elt option
    val find_last : (elt -> bool) -> t -> elt
    val find_last_opt : (elt -> bool) -> t -> elt option
    val iter : (elt -> unit) -> t -> unit
    val fold : (elt -> 'acc -> 'acc) -> t -> 'acc -> 'acc
    val map : (elt -> elt) -> t -> t
    val filter : (elt -> bool) -> t -> t
    val filter_map : (elt -> elt option) -> t -> t
    val partition : (elt -> bool) -> t -> t * t
    val split : elt -> t -> t * bool * t
    val is_empty : t -> bool
    val is_singleton : t -> bool
    val mem : elt -> t -> bool
    val equal : t -> t -> bool
    val compare : t -> t -> int
    val subset : t -> t -> bool
    val for_all : (elt -> bool) -> t -> bool
    val exists : (elt -> bool) -> t -> bool
    val to_list : t -> elt list
    val of_list : elt list -> t
    val to_seq_from : elt -> t -> elt Seq.t
    val to_seq : t -> elt Seq.t
    val to_rev_seq : t -> elt Seq.t
    val add_seq : elt Seq.t -> t -> t
    val of_seq : elt Seq.t -> t
  end
type mounted_projection = {
  scheduler : Signal.scheduler;
  scope : string;
  counts : (string, int) Hashtbl.t;
  state : Mounted_uuids.t Signal.state;
  mutable mounted : Mounted_uuids.t;
  mutable users : int;
}
val all_mounted_uuids : Lui_ui.ui_context -> Mounted_uuids.elt list
val mounted_uuids :
  scope:string -> Lui_ui.ui_context -> Mounted_uuids.t Signal.signal
val track_mounted :
  scope:string ->
  uuid:Mounted_uuids.elt ->
  Lui_elements.general Lui_elements.el -> Lui_elements.t
val lazy_children :
  key:string ->
  uuid:string ->
  min_height:float -> render:(unit -> 'a Lui_elements.el) -> Lui_elements.t
val lazy_rows :
  ?on_end:(unit -> unit) ->
  ?on_scroll_target:(Lui_ui.ui_context -> string -> (unit -> unit) -> unit) ->
  ?initial_rows:int ->
  ?editor_key:('a -> string) ->
  active_key:string option Signal.signal option ->
  key:('a -> string) ->
  cmp:(string -> string -> int) ->
  mount:('a Signal.signal -> [< Lui_elements.list_slot ] Lui_elements.el) ->
  estimate_height:('a -> float) -> 'a list Signal.signal -> Lui_elements.t
type 'a window_entry =
    Window_row of 'a
  | Window_preview of 'a * float
  | Window_gap of int * float
type window_bounds = {
  start : float;
  stop : float;
  visible_start : float;
  visible_stop : float;
  motion : Outline_motion.motion;
  revision : int;
  pinned : string list;
}
type window_view = {
  mounted_target : scope:string -> string -> int option;
  root : unit -> int;
  uncovered : top:float -> height:float -> y:float -> bool;
  promote : (int -> bool) -> bool;
  update :
    rect_of:(int -> (float * float * float) option) ->
    height:float ->
    top:float ->
    pinned:(int -> bool) ->
    reveal:(int * [ `Start | `End ] option -> unit) ->
    anchor:([ `End of int | `Row of int ] -> unit) ->
    at_end:bool -> fast:bool -> bool;
  export_begin : unit -> unit;
  export_end : unit -> unit;
}
val enable_windowed_rows : before_move:(int option -> unit) -> unit
val promote_preview : hit:(int -> bool) -> bool
val update_windows :
  ?at_end:bool ->
  ?fast:bool ->
  ?in_scroll:(int -> bool) ->
  ?top:float ->
  ?anchor:([ `End of int | `Row of int ] -> unit) ->
  rect_of:(int -> (float * float * float) option) ->
  height:float ->
  pinned:(int -> bool) -> reveal:(int * [ `Start | `End ] option -> unit) -> unit -> unit
module Chunk_heights :
  sig
    type key = Outliner_projection.body_chunk
    type !'a t
    val create : int -> 'a t
    val clear : 'a t -> unit
    val reset : 'a t -> unit
    val copy : 'a t -> 'a t
    val add : 'a t -> key -> 'a -> unit
    val remove : 'a t -> key -> unit
    val find : 'a t -> key -> 'a
    val find_opt : 'a t -> key -> 'a option
    val find_all : 'a t -> key -> 'a list
    val replace : 'a t -> key -> 'a -> unit
    val mem : 'a t -> key -> bool
    val length : 'a t -> int
    val stats : 'a t -> Hashtbl.statistics
    val add_seq : 'a t -> (key * 'a) Seq.t -> unit
    val replace_seq : 'a t -> (key * 'a) Seq.t -> unit
    val of_seq : (key * 'a) Seq.t -> 'a t
    val clean : 'a t -> unit
    val stats_alive : 'a t -> Hashtbl.statistics
  end
type window_offsets = { mutable offset : float; mutable gap : float; }
type mounted_row = {
  node : int;
  entry : Outliner_projection.row window_entry Signal.signal;
  pending_body : bool;
  mutable laid_out : bool;
}
val export_windows_begin : unit -> unit
val export_windows_end : unit -> unit
val main_rows :
  ?can_preview_page:(Outliner_projection.row -> bool) ->
  ?can_preview_journal:(Outliner_projection.row -> bool) ->
  ?can_preview_measured:(Outliner_projection.row -> bool) ->
  preview:(Outliner_projection.row -> float -> 'a Lui_elements.el) ->
  mount:(measured:float option ->
         Outliner_projection.row Signal.signal ->
         [< Lui_elements.list_slot ] Lui_elements.el) ->
  estimate_height:(Outliner_projection.row -> float) ->
  estimate_block_height:float ->
  active_key:Outliner_projection.Key_map.key option Signal.signal ->
  on_scroll_target:(Lui_ui.ui_context -> String.t -> (unit -> unit) -> unit) ->
  on_window_target:(Lui_ui.ui_context ->
                    (Outliner_projection.Key_map.key -> bool) -> 'b) ->
  on_end:(unit -> unit) ->
  Outliner_projection.t Signal.signal -> Lui_elements.t
val windows : window_view list ref
val windowed_rows_enabled : bool ref
val window_rows :
  ?can_preview_page:(Outliner_projection.row -> bool) ->
  ?can_preview_journal:(Outliner_projection.row -> bool) ->
  ?can_preview_measured:(Outliner_projection.row -> bool) ->
  preview_row:(Outliner_projection.row -> float -> 'a Lui_elements.el) ->
  mount:(measured:float option -> Outliner_projection.row Signal.signal -> [< Lui_elements.list_slot ] Lui_elements.el) ->
  estimate_height:(Outliner_projection.row -> float) ->
  estimate_block_height:float ->
  active_key:Outliner_projection.Key_map.key option Signal.signal ->
  on_window_target:(Lui_ui.ui_context -> (Outliner_projection.Key_map.key -> bool) -> 'b) ->
  on_end:(unit -> unit) ->
  Outliner_projection.t Signal.signal -> Lui_elements.t
