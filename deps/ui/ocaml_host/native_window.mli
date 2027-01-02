val layout_scancode : scancode:int -> keycode:int -> int
val shortcut_scancode :
  mac:bool -> scancode:int -> keycode:int -> modified_keycode:int -> keymod:int -> int
val with_autorelease_pool : (unit -> 'a) -> 'a
external updater_start : unit -> int = "logseq_updater_start"
external updater_check : unit -> unit = "logseq_updater_check"
external updater_auto : bool -> unit = "logseq_updater_auto"
external performance_time : unit -> float = "logseq_native_performance_time"
external reduced_motion : unit -> bool = "logseq_native_reduced_motion"
type wheel_source = Precise | Line | Momentum
external wheel_source : int -> int64 -> wheel_source = "logseq_native_wheel_source"
external prefers_dark : unit -> bool option = "logseq_native_prefers_dark"
external portal_prefers_dark : unit -> bool option = "logseq_portal_prefers_dark"
val resolve_linux_prefers_dark :
  omarchy:bool option ->
  sdl_theme:Sdl3.T.system_theme_enum ->
  portal:(unit -> bool option) ->
  gnome_desktop:bool ->
  gnome_dark:(unit -> bool) ->
  bool
external presentable : int -> bool = "logseq_native_window_presentable"
external is_wayland : unit -> bool = "logseq_native_wayland_video"
external set_icon_png : int -> string -> string option = "logseq_native_set_icon_png"
external cpu_presenter_create : int -> int -> int -> string option
  = "logseq_native_cpu_presenter_create"
external cpu_presenter_resize : int -> int -> int -> string option
  = "logseq_native_cpu_presenter_resize"
external cpu_presenter_update : int -> int * int * int * int -> bytes -> int -> string option
  = "logseq_native_cpu_presenter_update"
external cpu_presenter_present : int -> int * int * bool -> unit = "logseq_native_cpu_presenter_present"
external set_metal_layer_style : int -> float -> int * int * int * int -> unit
  = "logseq_native_set_metal_layer_style"
external memory_usage : unit -> int * int * int = "logseq_native_memory_usage"
external software_begin : int -> int * int * int -> unit = "logseq_native_software_begin"
external software_tile : int -> int * int * int * bytes -> unit = "logseq_native_software_tile"
type scroll_bands
val scroll_phase : scroll_bands -> int
val scroll_bands : unit -> scroll_bands
val scroll_tiles : scroll_bands -> int -> width:int -> height:int -> rows:int ->
  dy:int -> (int * int * int * bytes -> unit)
(* Immutable premultiplied BGRA snapshots, placed in drawable pixels. *)
type overlay = {
  key : int; width : int; height : int; pixels : bytes;
  x : float; y : float; w : float; h : float;
  anchor_x : float; anchor_y : float; angle : float; opacity : float;
}
val software_present : ?overlays:overlay array -> int -> unit
external software_owned_bytes : int -> int = "logseq_native_software_owned_bytes"
external software_read : int -> bytes = "logseq_native_software_read"
external software_hit : int -> bool = "logseq_native_software_hit"
external install_accessibility : int -> nativeint * bool = "logseq_native_install_accessibility"
external remove_accessibility : nativeint -> unit = "logseq_native_remove_accessibility"
external accessibility_publishing : bool -> unit = "logseq_native_accessibility_publishing"
external set_ime_character_rects : int -> string -> float array -> unit = "logseq_native_set_ime_character_rects"
type text_input = {
  window : Lui_sdl3.window;
  mutable held : bool;
  mutable wanted : bool option;
  mutable active : bool option;
}
val text_input : Sdl3.T.window -> text_input
val request_text_input : ?secure:bool -> text_input -> bool -> unit
val hold_pointer : text_input -> bool -> unit
val drag_regions :
  candidates:Host_interaction.Node_ids.t ->
  store:Lui_store.t ->
  rect_of:(Host_interaction.Node_ids.elt -> Lui_scene.rect) ->
  scale:float -> blocked:Lui_scene.rect list -> float array
val install : Sdl3.T.window -> 'a -> unit
val dispose : Sdl3.T.window -> unit
module Sdl = Lui_sdl3
module Input = Lui_window.Input
type input_state = { mutable keymod : int; mac : bool; }
val input_state : keymod:int -> mac:bool -> input_state
val input_of_event : input_state -> Sdl.Event.t -> Input.t option
external software_dispose : int -> unit = "logseq_native_software_dispose"
val mods_of_keymod : int -> Input.mods
external set_drag_regions : int -> float array -> unit = "logseq_native_drag_regions"
val current_modifiers : input_state -> Input.mods

val selection_items : editing:bool -> label:(string -> string) -> (int * string) list
val selection_action : int -> copy:(unit -> unit) -> select_all:(unit -> unit) -> clipboard:([ `Cut | `Paste ] -> unit) -> unit
