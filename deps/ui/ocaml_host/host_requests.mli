module Lui_text = Host_platform.Text
module J = Yojson.Safe
module Lui_shell = Host_platform.Shell
val spawn_native_window :
  ?env:string array ->
  ?stdin:Unix.file_descr ->
  ?stdout:Unix.file_descr -> string -> string list -> int
val spawn_auxiliary_window :
  stdin:Unix.file_descr -> ?stdout:Unix.file_descr -> string list -> int
type env = {
  store : Lui_store.t;
  ui : Lui_window.Ui.t;
  rects : Lui_window.Rects.t;
  rect_of : int -> Lui_scene.rect;
  scale : unit -> float;
  measure : int -> string -> float * float;
  image_size_of : int -> (int * int * string) option;
  text_layout : int -> string -> Lui_text.layout * float * float;
  text_flow : int -> Text_engine.flow_surface option;
  apply_batch : Lui_protocol.patch_batch -> unit;
  apply_actions : Lui_window.action list -> unit;
  set_ime_rect : Lui_scene.rect -> unit;
  focused_text_input : int -> unit;
  repaint : unit -> unit;
  open_graph_link : string -> unit;
  toggle_native_performance : unit -> unit;
}
val install : ?test_dir:string -> env -> unit
val inflate_zip_entry : expected_size:int -> string -> string
type pending_scroll_top = { scroll_node : int; scroll_top : float; }
val flush_pending_scroll_tops : unit -> unit
type ed_group = { group_node : int; group_indices : int array; }
type ed_ctx = {
  sink : int;
  ox : float;
  oy : float;
  runs : (int * int) array;
  kinds : string array;
  nodes : int array;
  groups : ed_group array;
}
type editor_hit = { offset : int; upstream : bool; }
val accessibility_editor :
  sink:int -> block_id:string -> source:string -> (env * ed_ctx) option
val accessibility_line_starts : env -> ed_ctx -> string -> int list
val accessibility_bounds :
  ?visual_order:bool ->
  env ->
  ed_ctx ->
  clip:Lui_scene.rect -> caret:int -> (int * int * Lui_scene.rect) list
external native_menu_selected_modifiers : unit -> int = "logseq_native_menu_selected_modifiers"
val editor_caret_key : unit -> (string * int) option
val editor_caret_window_rect : Lui_ime.state -> Lui_scene.rect option
val editor_ime_rects : Lui_ime.state -> string * float array
val editor_overlay_ops :
  ime:Lui_ime.state -> color:Lui_scene.color -> Lui_scene.op list
val ensure_ed_focus : unit -> unit
type editor_pointer = { mutable drag : (string * editor_hit) option; }
type pending_multi_click = {
  multi_bid : string;
  multi_clicks : int;
  multi_at : float;
}
val editor_pointer : unit -> editor_pointer
val handle_editor_pointer :
  env ->
  editor_pointer ->
  path:int list -> Lui_window.Input.t -> Lui_window.action list option
val mark_autofocus_claimed : int -> unit
val claim_autofocus :
  Host_interaction.Node_ids.t -> Lui_protocol.patch_batch -> unit
val flush_pending_focus : restore_editor:bool -> unit
val windows_clipboard_paths : unit -> string list
val linux_clipboard_paths : unit -> string list
val clipboard_image : unit -> Js.Json.t option
val open_confirmed_path : string -> In_channel.t option
val prepare_confirmed_clipboard_file :
  repo:string -> string -> Asset_dom.prepared_asset option Js.Promise.t
val open_linux_picked_file : string -> Unix.file_descr option
type credential_operation = Get | Set of string | Delete | Add of string
val credential_call_with_basic_fallback :
  ?system:string ->
  ?native_call:(int -> string -> string -> string -> bool -> int * string option) ->
  ?basic_call:(int -> string -> string -> string -> int * string option) ->
  allow_basic_fallback:bool ->
  int -> string -> string -> string -> bool ->
  int * string option * Platform.credential_storage_tier
val start_accessory :
  (unit -> Lui_protocol.patch_batch list) ->
  unit -> Lui_protocol.patch_batch list
val drain : Lui_sdl3.window -> unit
val drain_dom_focus : ?keyboard_focus:bool -> unit -> unit
val env : env option ref
val rect_json : scale:float -> Lui_scene.rect -> J.t
val jstr_opt : string -> J.t -> string option
val clipboard_file_paths : ?gnome:bool -> string -> string list
val popup_native_menu : Yojson.Safe.t -> int
val reset_editor_pointer : editor_pointer -> unit
val caret_rect : ?upstream:bool -> env -> ed_ctx -> int -> float * float * float
val offset_at : env -> ed_ctx -> int -> int -> int
val line_ranges : env -> ed_ctx -> string
val editor_focus_bid : string option ref
val pending_focus_reveal : string option ref
val ensure_ed_focus_ : env -> unit
val ed_ctx : env -> string -> ed_ctx option
val pending_focus : (string * bool) list ref
val try_set_input_focus : env -> string -> bool -> bool
val handle : ?keyboard_focus:bool -> string -> unit
val scroll_into_view :
  rect_of:(int -> Lui_scene.rect) -> Lui_window.Ui.t -> Lui_store.t ->
  int * [ `Start | `End ] option -> Lui_window.action list
val dom_op : ?keyboard_focus:bool -> env -> string -> string -> unit
val laid_out_editor_caret : ?ime:Lui_ime.state -> env -> Lui_scene.rect option
val model_caret_rect : env -> ed_ctx -> int -> float * float * float
val scroll_height : env -> ed_ctx -> float
val source_offset : ?tag_hit:(int -> int -> int -> int option) -> ?before_opening:bool -> ed_ctx -> ed_group -> Text_engine.flow_surface -> bias:[< `After | `Before | `Hit > `After `Hit ] -> int -> int
val run_of_off : ed_ctx -> int -> int
val display_offset : ed_ctx -> Text_engine.flow_surface -> int -> int -> int
val selection_rects : env -> ed_ctx -> int * int -> Lui_scene.rect list
val files_below :
  ?db_graph:bool ->
  string -> string -> string list ref -> J.t list -> J.t list
