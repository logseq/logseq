module Editor_ime :
  sig
    val create : unit -> 'a option ref
    val current : ('a * 'b) option ref -> focused:'a -> 'b option
    val feed :
      ('a * Lui_ime.state) option ref -> sink:'a -> Lui_ime.input -> unit
  end
val windows_window_shortcut :
  Lui_window.Input.mods -> repeat:bool -> string -> [ `Restart | `New_window ] option
val code_block_leave_chord : Lui_window.Input.key -> Lui_window.Input.mods -> bool
val text_entry : string -> bool
val read_copy_allowed : target:string -> focused:string -> bool
val handle_key_or_default :
  Lui_window.Input.t ->
  handle_key:(Lui_window.Input.t -> bool) ->
  handle_default:(Lui_window.Input.t -> bool) -> bool
val navigation_step :
  Lui_window.Input.key ->
  Lui_window.Input.mods ->
  [> `End | `Line of float | `Page of float | `Start ] option
val navigation_offset :
  offset:float ->
  cap:Float.t ->
  height:float ->
  scale:float ->
  [< `End | `Line of float | `Page of float | `Start ] -> float
val outliner_vertical_key_first :
  menu_open:bool ->
  overlay_open:bool ->
  selection_bar_chrome:bool ->
  selection_active:bool ->
  initial_selection_available:bool ->
  focused_in_main:bool ->
  bool
val logical_scroll_offset :
  current_scale:float -> pending_rescale:float option -> float -> float
val in_active_pane : Lui_store.t -> int -> bool
val navigation_pane :
  Lui_store.t ->
  overlay:int ->
  modal:int option ->
  focused_pane:int -> main:(unit -> int) -> scrollable:(int -> bool) -> int
val context_anchor : Lui_store.t -> int -> 'a -> 'a option
val property_menu_trigger : Lui_store.t -> int -> bool
val property_menu_paint_state :
  Lui_store.t -> keyboard:bool -> hovered:int -> int -> Lui_paint.state -> Lui_paint.state
val hover_submenu : Lui_window.Ui.t -> Lui_store.t -> int list -> unit
val handle_menu_pointer :
  Lui_window.Ui.t -> Lui_store.t -> int list -> Lui_window.Input.t -> (unit -> 'a) -> 'a
val native_menu_position :
  Lui_store.t ->
  int ->
  rect_of:(int -> Lui_scene.rect option) ->
  window_scale:float ->
  [> `At_anchor of
       [> `Assoc of (string * [> `Float of float | `String of string ]) list
       ]
   | `At_point
   | `Awaiting_anchor ]
val native_menu_spec :
  ?anchor:([> `Bool of bool
            | `Float of 'b
            | `List of
                ([> `Assoc of
                      (string *
                       [> `Bool of bool
                        | `Int of int
                        | `List of 'c list
                        | `String of string ])
                      list ]
                 as 'c)
                list ]
           as 'a) ->
  Lui_store.t ->
  int -> x:'b -> y:'b -> [> `Assoc of (string * 'a) list ] option
type hit_snapshot = {
  hit_store : Lui_store.t;
  hit_rects : Lui_window.Rects.t;
  hit_revision : int;
  hit_epoch : int;
  hit_index : Lui_spatial.t;
}
type hit_cache = { mutable hit_snapshot : hit_snapshot option; }
val hit_cache : unit -> hit_cache
val hit_index :
  hit_cache ->
  store:Lui_store.t -> rects:Lui_window.Rects.t -> epoch:int -> Lui_spatial.t
val point_hit_index :
  store:Lui_store.t ->
  rects:(int, Lui_scene.rect) Hashtbl.t ->
  x:float -> y:float -> Lui_spatial.t
type editor_cache = {
  mutable store : Lui_store.t option;
  mutable revision : int;
  mutable candidate : string option;
}
val find_editor : Lui_store.t -> (int -> bool) -> int option
val editor_cache : unit -> editor_cache
val editor_candidate : editor_cache -> Lui_store.t -> string option
val editor_fill :
  clip:('a -> Lui_scene.rect) ->
  color:Lui_scene.color -> 'a -> Lui_scene.op list
val caret_ops :
  ?clip:(Lui_scene.rect -> Lui_scene.rect) ->
  scale:float -> color:Lui_scene.color -> Lui_scene.rect -> Lui_scene.op list
val advance_frame :
  Lui_window.Ui.t -> Lui_host.t -> now:float -> reduced_motion:bool -> unit
val apply_event_batch :
  Lui_host.t -> Lui_protocol.event -> Lui_protocol.patch_batch -> bool
val paints_window_control_face : Lui_store.t -> int -> bool
val prepare_paint : Lui_window.Ui.t -> Lui_host.t -> unit
val has_attribute : string -> string -> bool
val titlebar_node : Lui_store.t -> int -> bool
val window_control : Lui_store.t -> int -> bool
module Node_ids :
  sig
    type elt = Int.t
    type t = Set.Make(Int).t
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
module Node_map :
  sig
    type key = Int.t
    type 'a t = 'a Map.Make(Int).t
    val empty : 'a t
    val add : key -> 'a -> 'a t -> 'a t
    val add_to_list : key -> 'a -> 'a list t -> 'a list t
    val update : key -> ('a option -> 'a option) -> 'a t -> 'a t
    val singleton : key -> 'a -> 'a t
    val remove : key -> 'a t -> 'a t
    val merge :
      (key -> 'a option -> 'b option -> 'c option) -> 'a t -> 'b t -> 'c t
    val union : (key -> 'a -> 'a -> 'a option) -> 'a t -> 'a t -> 'a t
    val cardinal : 'a t -> int
    val bindings : 'a t -> (key * 'a) list
    val min_binding : 'a t -> key * 'a
    val min_binding_opt : 'a t -> (key * 'a) option
    val max_binding : 'a t -> key * 'a
    val max_binding_opt : 'a t -> (key * 'a) option
    val choose : 'a t -> key * 'a
    val choose_opt : 'a t -> (key * 'a) option
    val find : key -> 'a t -> 'a
    val find_opt : key -> 'a t -> 'a option
    val find_first : (key -> bool) -> 'a t -> key * 'a
    val find_first_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val find_last : (key -> bool) -> 'a t -> key * 'a
    val find_last_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val iter : (key -> 'a -> unit) -> 'a t -> unit
    val fold : (key -> 'a -> 'acc -> 'acc) -> 'a t -> 'acc -> 'acc
    val map : ('a -> 'b) -> 'a t -> 'b t
    val mapi : (key -> 'a -> 'b) -> 'a t -> 'b t
    val filter : (key -> 'a -> bool) -> 'a t -> 'a t
    val filter_map : (key -> 'a -> 'b option) -> 'a t -> 'b t
    val partition : (key -> 'a -> bool) -> 'a t -> 'a t * 'a t
    val split : key -> 'a t -> 'a t * 'a option * 'a t
    val is_empty : 'a t -> bool
    val is_singleton : 'a t -> bool
    val mem : key -> 'a t -> bool
    val equal : ('a -> 'a -> bool) -> 'a t -> 'a t -> bool
    val compare : ('a -> 'a -> int) -> 'a t -> 'a t -> int
    val for_all : (key -> 'a -> bool) -> 'a t -> bool
    val exists : (key -> 'a -> bool) -> 'a t -> bool
    val to_list : 'a t -> (key * 'a) list
    val of_list : (key * 'a) list -> 'a t
    val to_seq : 'a t -> (key * 'a) Seq.t
    val to_rev_seq : 'a t -> (key * 'a) Seq.t
    val to_seq_from : key -> 'a t -> (key * 'a) Seq.t
    val add_seq : (key * 'a) Seq.t -> 'a t -> 'a t
    val of_seq : (key * 'a) Seq.t -> 'a t
  end
type viewport_marker = Lazy_row | Pagination
type viewport_markers = {
  mutable markers : viewport_marker Node_map.t;
  mutable in_order : (int * viewport_marker) list option;
}
type geometry_nodes = {
  frames : (int, Lui_protocol.event option) Hashtbl.t;
  mutable scrollables : Node_ids.t;
  mutable drag_candidates : Node_ids.t;
  mutable autofocus_fields : Node_ids.t;
  mutable pdf_nodes : Node_ids.t;
  mutable canvas_wheel_nodes : Node_ids.t;
  mutable fit_containers : Node_ids.t;
  viewport : viewport_markers;
}
val geometry_nodes : unit -> geometry_nodes
val update_geometry_nodes :
  ?dropped_scrollable:(Node_ids.elt -> unit) ->
  geometry_nodes -> Lui_store.t -> Lui_protocol.patch_batch -> unit
val frame_changes :
  geometry_nodes ->
  store:Lui_store.t ->
  rect_of:(int -> Lui_scene.rect) -> scale:float -> Lui_protocol.event list
val refresh_rects :
  ?transforms:(int, float * float) Hashtbl.t ->
  store:Lui_store.t ->
  base:(int -> Lui_scene.rect) ->
  scroll_x:(int -> float) ->
  scroll_y:(int -> float) -> (int, Lui_scene.rect) Hashtbl.t -> unit
val note_rect_edits :
  (int, unit) Hashtbl.t -> Lui_store.t -> Lui_protocol.patch_batch -> unit
val refresh_changed_rects :
  moved:(int, unit) Hashtbl.t ->
  touched:(int, unit) Hashtbl.t ->
  store:Lui_store.t ->
  base:(int -> Lui_scene.rect) ->
  shift:(int -> float * float) -> (int, Lui_scene.rect) Hashtbl.t -> unit
val seal_overlay : Lui_scene.t -> unit
val scroll_shifts :
  store:(unit -> Lui_store.t) ->
  scroll_epoch:(unit -> int) ->
  scroll_x:(int -> float) -> scroll_y:(int -> float) -> int -> float * float
val clip_to_scroll_ancestors :
  store:Lui_store.t ->
  rect_of:(int -> Lui_scene.rect) -> int -> Lui_scene.rect -> Lui_scene.rect
val content_bounds :
  store:Lui_store.t ->
  rect_of:(int -> Lui_scene.rect) -> int -> float * float * float * float
val measure_width : float -> float
val scroll_extent :
  Lui_scene.rect -> right:float -> bottom:float -> float * float
val capture_frame :
  minimum:int ->
  usable_y:int ->
  usable_height:int ->
  y:int ->
  height:int ->
  backing:float ->
  viewport:Lui_scene.rect ->
  content_top:float -> content_bottom:float -> int * int
val rect_approaches_viewport :
  width:float -> height:float -> Lui_scene.rect -> bool
val rearm_viewport_rows :
  (int, 'a) Hashtbl.t -> Lui_protocol.patch_batch -> unit
val viewport_candidates :
  viewport_markers -> Lui_store.t -> (Node_map.key * viewport_marker) list
val viewport_events :
  ?pinned:(Node_map.key -> bool) ->
  viewport_markers ->
  store:Lui_store.t ->
  rect_of:(Node_map.key -> Lui_scene.rect) ->
  height:float ->
  lazy_fired:(Node_map.key, unit) Hashtbl.t ->
  virt_end_fired:(Node_map.key, float) Hashtbl.t ->
  emit:(string -> Node_map.key -> unit) -> unit
val lazy_mount_groups : Lui_store.t -> int list -> (int * int list) list
type presentation = { mutable pending : bool; }
type memory_replay_mode = Replay_off | Replay_changes | Replay_continuous
val memory_replay_mode : enabled:bool -> string option -> memory_replay_mode
val can_render :
  replay:memory_replay_mode -> visible:bool -> backing:bool -> bool
val should_paint :
  replay:memory_replay_mode ->
  visible:bool -> backing:bool -> dirty:bool -> bool
type presentation_activity = Untracked | Latency_only | Retained_frames
val presentation_activity : Lui_window.Input.t -> presentation_activity
val presentation : unit -> presentation
val present : presentation -> ready:bool -> submit:('a -> 'b) -> 'a -> bool
val presentation_due : presentation -> bool
type 'key overlay_cache = {
  mutable overlay :
    ('key * int * Lui_scene.op list * Lui_scene.glyph list) option;
}
val overlay_cache : unit -> 'a overlay_cache
val overlay_cached :
  'a overlay_cache ->
  key:'a -> Lui_scene.t -> (unit -> Lui_scene.op list) -> Lui_scene.op list
val pointer_cursor :
  ?shift:bool ->
  Lui_window.Ui.t -> Lui_store.t -> Lui_window.Rects.t -> int -> string
val node_has_attribute : Lui_store.t -> int -> string -> bool
