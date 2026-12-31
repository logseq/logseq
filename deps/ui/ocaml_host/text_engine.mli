module Lui_text = Host_platform.Text
module Int_tbl : Hashtbl.S with type key = int
val scene_text_params : Lui_scene.text_params
type slot = {
  sl_x : int;
  sl_y : int;
  sl_w : int;
  sl_h : int;
  sl_left : int;
  sl_top : int;
  sl_colored : bool;
  sl_subpixel : bool;
}
type flow_piece = { piece_node : int; piece_lo : int; piece_hi : int; }
type flow_projection = {
  flow_lo : int;
  flow_hi : int;
  content_lo : int;
  content_hi : int;
}
type flow_range = {
  range_node : int;
  range_projection : flow_projection;
  range_visible : bool;
  range_object : (float * float * float) option;
}
type flow_body = {
  flow_spans : Lui_text.span list;
  flow_ranges : flow_range list;
  flow_range_table : (int, flow_projection) Hashtbl.t;
  flow_pieces : flow_piece array;
  flow_objects : flow_range list;
  mutable title_layout :
    (float * Lui_text.font * float * int option * Lui_text.layout) option;
  mutable flow_results :
    (float * float * Lui_text.font * float option * int option
     * Lui_paint.text_flow_layout) list;
}
type flow_surface = {
  surface_layout : Lui_text.layout;
  surface_x : float;
  surface_y : float;
  surface_ranges : (int, flow_projection) Hashtbl.t;
}
type font_spec = {
  fs_size : float option;
  fs_weight : int option;
  fs_family : string option;
  fs_italic : bool option;
  fs_white_space : string option;
  fs_decoration : string option;
  fs_letter_spacing : float option;
  fs_line_height : (int * Lui_protocol.wire_value) option;
}
type font_cache = {
  fonts : Lui_text.font Int_tbl.t;
  font_specs : font_spec Int_tbl.t;
  font_metrics : Lui_text.metrics Int_tbl.t;
  line_heights : float option Int_tbl.t;
  mutable last_font : (string option * int * bool * float * Lui_text.font) option;
  mutable font_stamp : (Lui_store.t * int * int) option;
}
type vector_text_event = {
  vt_group : int;
  vt_x : float;
  vt_baseline : float;
  vt_text : string;
  vt_font : Lui_text.font;
  vt_color : Lui_scene.color;
}
type editing_layout_entry = {
  mutable cache : Lui_text.Cache.t;
  mutable node_revision : int;
  mutable last_used : int;
  mutable active_input : bool;
}

type t = {
  scene : unit -> Lui_scene.t;
  scale : unit -> float;
  store : unit -> Lui_store.t;
  coverage : unit -> Host_platform.display_coverage;
  slot_buckets :
    (Lui_text.font * int * int * Host_platform.display_coverage, slot option Int_tbl.t) Hashtbl.t;
  mutable slot_total : int;
  mutable last_slot_bucket :
    (Lui_text.font * int * int * Host_platform.display_coverage * slot option Int_tbl.t) option;
  layouts : Lui_text.Cache.t;
  font_cache : font_cache;
  editing_layouts : editing_layout_entry Int_tbl.t;
  mutable editing_clock : int;
  mutable layout_revision : int;
  flow_bodies : (int * int * int * flow_body option) Int_tbl.t;
  flow_candidates : unit Int_tbl.t;
  mutable flow_candidates_synced : bool;
  mutable flow_candidate_updates : int list;
  flow_placements : Lui_paint.text_placement Int_tbl.t;
  foreground_memo : Lui_scene.color option Int_tbl.t;
  mutable flow_placement_stamp : (Lui_store.t * int) option;
  mutable flow_revision : int;
  mutable synced_store : Lui_store.t option;
  mutable synced_store_rev : int;
  mutable synced_layout_rev : int;
  mutable input_node : int;
  mutable input_session : int;
  mutable input_caret : int;
  mutable input_anchor : int;
  mutable input_text : string;
  mutable input_ime : Lui_ime.state;
  mutable input_visible : bool;
  mutable input_next : float option;
  mutable input_pan : float;
  mutable input_pan_y : float;
  mutable vector_text_capture : bool;
  mutable vector_text_group : int;
  mutable vector_text_events : vector_text_event list;
}
val create :
  scene:(unit -> Lui_scene.t) ->
  scale:(unit -> float) -> store:(unit -> Lui_store.t) -> t
val slot_count : t -> int
val note_batch : t -> Lui_store.t -> Lui_protocol.patch_batch -> unit
val finish_batch : t -> Lui_store.t -> unit
val start_vector_text_capture : t -> unit
val vector_text_events : t -> vector_text_event list
val text_flow : t -> int -> float -> Lui_paint.text_flow_layout option
val wrapped_title_end_hit :
  t ->
  int ->
  Lui_scene.rect ->
  rect_of:(int -> Lui_scene.rect option) -> x:float -> y:float -> bool option
val text_flow_ops :
  t ->
  Lui_paint.ctx ->
  int -> Lui_scene.rect -> Lui_scene.color -> Lui_scene.op list option
val text_ops :
  ?ink_at:(int -> Lui_scene.color) ->
  ?positioned:Lui_text.layout * float * float ->
  t ->
  int -> Lui_scene.rect -> Lui_scene.color -> string -> Lui_scene.op list
val measure : Lui_store.t -> int -> scale:float -> float * float
val measure_text : ?width:float -> t -> int -> string -> float * float
val fit_multiline : (float -> Lui_text.layout) -> float -> Lui_text.layout
val flow_span_rects : Lui_text.layout -> int -> int -> Lui_text.rect list
val block_hit : Lui_text.layout -> float * float -> int
type input_layout = {
  shaped : Lui_text.layout;
  origin_x : float;
  origin_y : float;
  inner : Lui_scene.rect;
  alignment : Lui_paint.text_align;
  to_shown : int -> int;
  from_shown : int -> int;
}
val code_accessibility_bounds :
  t ->
  int ->
  Lui_scene.rect ->
  clip:Lui_scene.rect ->
  text:string -> caret:int -> (int * int * Lui_scene.rect) list
val wrapped_title_text_hit :
  t ->
  title:int ->
  title_rect:Lui_scene.rect ->
  rect_of:(int -> Lui_scene.rect option) ->
  node:int -> rect:Lui_scene.rect -> x:float -> y:float -> int option
val bind_input : t -> Lui_window.Ui.t -> unit
val fold_placeholder_at :
  t ->
  ui:Lui_window.Ui.t ->
  int -> Lui_scene.rect -> x:float -> y:float -> (int * int) option
val tick_input : t -> Lui_window.Ui.t -> now:float -> int option
val input_deadline : t -> float option
val utf8_cursor : string -> int -> int
type composition = {
  source : string;
  start : int;
  source_end : int;
  display_end : int;
}
val code_color : string -> string option
val code_ink :
  ?composition:composition ->
  color_of:(string -> Lui_scene.color option) ->
  node:int ->
  foreground:Lui_scene.color ->
  folding:Native_code_folding.t option ->
  string -> (int -> Lui_scene.color) option
val input_caret_rect :
  t -> Lui_window.Ui.t -> int -> Lui_scene.rect -> Lui_scene.rect
val control_text_ops :
  t ->
  ui:Lui_window.Ui.t ->
  color_of:(string -> Lui_scene.color option) ->
  int -> Lui_scene.rect -> Lui_scene.color -> string -> Lui_scene.op list
val shaped_flow : t -> int -> float -> (flow_body * Lui_text.layout) option
val flow_press_rect : t -> rect_of:(int -> Lui_scene.rect) -> int -> Lui_scene.rect -> Lui_scene.rect
val flow_hit_filter : t -> int -> Lui_scene.rect -> x:float -> y:float -> (int -> bool) option
val flow_surface : t -> int -> Lui_scene.rect -> flow_surface option
val text_layout : ?display_only:bool -> t -> int -> Lui_scene.rect -> string -> Lui_text.layout * float * float
val is_title_flow : Lui_store.t -> int -> bool
val input_layout : ?folding:Native_code_folding.t -> ?display_only:bool -> t -> int -> Lui_scene.rect -> string -> input_layout
val input_caret : t -> input_layout -> int -> Lui_scene.rect
type read_selection
val read_nodes : read_selection -> (int -> unit) -> unit
val read_press : t -> int -> (int -> Lui_scene.rect) -> x:float -> y:float -> read_selection option
val read_move :
  t -> (int -> Lui_scene.rect) -> read_selection -> x:float -> y:float -> read_selection option
val read_select_all : read_selection -> read_selection
val read_text : ?at:(float * float) -> ?copy:bool -> t -> (int -> Lui_scene.rect) -> read_selection -> string option
val read_highlight : t -> int -> Lui_scene.rect -> read_selection -> Lui_scene.op list
val parse_len : string -> float option
val create_with_coverage : coverage:(unit -> Host_platform.display_coverage) -> scene:(unit -> Lui_scene.t) -> scale:(unit -> float) -> store:(unit -> Lui_store.t) -> t
val inherited_str : Lui_store.t -> int -> string -> string option
val ordinary_input : Lui_store.t -> int -> bool
val is_code_editor : Lui_store.t -> int -> bool
val folded_text : int -> string -> string
val pad_size : Lui_store.t -> int -> scale:float -> float * float -> float * float
val input_offset : t -> int -> float
val input_offset_y : t -> int -> float
val font_of : Lui_store.t -> int -> Lui_text.font
val cached_text_decoration : t -> Lui_store.t -> int -> string option
val inherited_weight : Lui_store.t -> int -> int option
val inherited_str : Lui_store.t -> int -> string -> string option
val is_flow_root : Lui_store.t -> int -> bool
val line_height_of : Lui_store.t -> int -> float option
val shaped_flow_in_rect : t -> int -> Lui_scene.rect -> (flow_body * Lui_text.layout * Lui_scene.rect) option
