type attrs = {
  path : string;
  identity : string;
  repo : string;
  instance : string;
  filename : string;
  page : int;
  page_request : int;
  scale_text : string;
  theme : string;
  hls_json : Yojson.Safe.t;
  ref_hl : string;
  ref_hl_request : int option;
  can_annotate : bool;
  can_register : bool;
  highlight_mode : bool;
  area_mode : bool;
  dashed : bool;
  automenu : bool;
  last_color : string;
  popout : bool;
  toolbar_left : int;
  labels : (string * string) list;
  panel : string;
  command : Yojson.Safe.t option;
}
type geometry = {
  toolbar_h : float;
  content : Lui_scene.rect;
  page_margin : float;
  device_scale : float;
}
type drag_selection_key = {
  start_page : int;
  end_page : int;
  start_point : float * float;
  end_point : float * float;
}
type drag_selection_cache = {
  cached_key : drag_selection_key;
  cached_pages : (int * Yojson.Safe.t list) list;
}
type drag = {
  node : int;
  area : bool;
  x0 : float;
  y0 : float;
  mutable x1 : float;
  mutable y1 : float;
  mutable live_selection : drag_selection_cache option;
}
type pending_area_payload = {
  pending_area_id : string;
  pending_area_page : int;
  pending_area_rect : Yojson.Safe.t;
  pending_area_png : string;
}
type menu = {
  node : int;
  hl_id : string;
  copy_text : string option;
  pending_text : string option;
  pending_area : pending_area_payload option;
  menu_x : float;
  menu_y : float;
}
type text_selection = {
  actions : menu;
  pages : (int * Yojson.Safe.t list) list;
}
type search = {
  query : string;
  match_case : bool;
  hits : (int * Host_pdf.box list) array;
  mutable selected : int;
}
type reveal = Search_hit of Host_pdf.box list | Bookmark of float * float
type highlight_flash = {
  id : string;
  started : float;
  mutable timer : int option;
}
type toolbar_layout_state = {
  layout_pager : (int * int) option;
  layout_positions : (string * (float * float)) list;
  layout_overflow : string list;
}
type viewer_state = {
  mutable anchor_page : int;
  mutable scroll_x : float;
  mutable scroll_y : float;
  mutable scrollbar_grab : float option;
  mutable keyboard_scroll_focus : int option;
  mutable drag : drag option;
  mutable menu : menu option;
  mutable selection : text_selection option;
  key : string * string;
  document : Host_pdf.retained option;
  mutable page_request : int;
  mutable scroll_page : int option;
  page_count : int;
  shortcut_keys : Keymap_data.chord;
  page_sizes : (int, float * float) Hashtbl.t;
  mutable rendered_scale : float;
  mutable pending_scale : (string * string) option;
  mutable last_jump : int option;
  mutable highlight_flash : highlight_flash option;
  mutable search : search option;
  mutable search_job : bool Atomic.t option;
  mutable last_command : int option;
  mutable reveal : (int * reveal) option;
  mutable panel_bounds : (int * int * int) option;
  mutable toolbar_layout : toolbar_layout_state;
}
val has_viewer : unit -> bool
type cached_page = { image : Lui_scene.image; mutable used_at : int; }
val release_unmounted : Lui_store.t -> unit
val logical : Lui_paint.ctx -> float -> float
type toolbar_plan = {
  row_buttons : string list;
  overflow_actions : string list;
}
exception Pdf_parse_error
type pdf_dict_entry = { pdf_key : string; pdf_value : string; }
val paint :
  repaint:(int -> unit) ->
  Lui_paint.ctx ->
  Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list
val activate_toolbar_action :
  repaint:(int -> unit) ->
  Lui_store.t ->
  scale:float ->
  frame:Lui_scene.rect ->
  node_id:int -> instance:int -> trigger:int -> string -> unit
val owns_scroll_keys : Lui_store.t -> bool

val handle_key :
  Lui_store.t ->
  ui:Lui_window.Ui.t ->
  scale:float ->
  rect_of:(int -> Lui_scene.rect) ->
  ?key_name:string -> Lui_window.Input.t -> bool
val handle_pointer_press : focused:int -> hit_path:(unit -> int list) -> bool
val note_pointer : float -> float -> unit
type pinch_anchor
val handle_gesture :
  ?pinch:pinch_anchor option ref ->
  Lui_store.t ->
  scale:float ->
  rect_of:(int -> Lui_scene.rect) ->
  hit_path:(x:float -> y:float -> int list) -> x:float -> y:float ->
  [ `Zoom of float | `Scroll of (unit -> float * float) ] -> bool
val scrollbar_hit :
  Lui_store.t -> int -> scale:float -> rect_of:(int -> Lui_scene.rect) ->
  x:float -> y:float -> bool
val handle_input :
  Lui_store.t ->
  scroll_input:(Lui_window.Input.t -> Lui_window.Input.t) ->
  momentum:bool ->
  scale:float ->
  rect_of:(int -> Lui_scene.rect) ->
  hit_path:(x:float -> y:float -> int list) -> Lui_window.Input.t -> bool
val attrs_of : Lui_store.t -> int -> attrs option
val state_for : int -> attrs -> viewer_state
val report_viewport_page : int -> viewer_state -> attrs -> Lui_scene.rect -> (int * Lui_scene.rect) list -> unit
val current_page : viewer_state -> attrs -> int
val states : (int, viewer_state) Hashtbl.t
val last_pointer : (float * float) ref
val pdf_context : float -> Lui_scene.rect -> Lui_paint.ctx
val geometry : Lui_paint.ctx -> attrs -> Lui_scene.rect -> geometry
val unscrolled_page : viewer_state -> attrs -> geometry -> int -> Lui_scene.rect
val cached_drag_selection : drag -> drag_selection_key -> (drag_selection_key -> (int * Yojson.Safe.t list) list) -> (int * Yojson.Safe.t list) list
val pages_in_view : viewer_state -> attrs -> geometry -> (int * Lui_scene.rect) list
val live_selection_key : viewer_state -> attrs -> geometry -> drag -> drag_selection_key option
val highlight_rect : Lui_scene.rect -> Yojson.Safe.t -> Lui_scene.rect option
val master_rect_json : Lui_scene.rect -> float -> float -> float -> float -> Yojson.Safe.t
val toolbar_action_names : attrs -> string list
val plan_toolbar : width:float -> scale:float -> toolbar_left:float -> string list -> toolbar_plan
val button_rects : Lui_paint.ctx -> toolbar_plan -> Lui_scene.rect -> (string * Lui_scene.rect) list
val toolbar_trailing : float
val parse_xref_stream : string -> (int, int) Hashtbl.t * pdf_dict_entry list
val metadata_structure_rows : string -> (string * Yojson.Safe.t) list
val invert_rgb : bytes -> unit
val image_cache : (string * int * int * bool, cached_page) Hashtbl.t
val image_cache_bytes : int ref
val image_cache_clock : int ref
val image_cache_limit : int
