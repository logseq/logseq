type env = {
  host_window : unit -> Lui_webview.host_window;
  on_zoom_shortcut : Lui_webview.zoom_shortcut -> unit;
  backing_scale : unit -> float;
  clip_of : int -> Lui_scene.rect -> Lui_scene.rect;
  occluded : int -> Lui_scene.rect -> bool;
  defer_embed : unit -> bool;
  corner : unit -> Lui_scene.rect;
}
type content = Embed of string option | Audio | Video | Browser
type browser_toolbar
val toolbar_direction : browser_toolbar -> int
type playback_check
type state = {
  id : int;
  mutable source : string;
  mutable content : content;
  mutable view : Lui_webview.t option;
  mutable playback_check : playback_check option;
  mutable offscreen : bool;
  mutable composited : bool;
  mutable input_frame : (Lui_webview.rect * int) option;
  mutable image : Lui_scene.image option;
  mutable error : string;
  mutable painted_frame : int;
  mutable player_ready : bool;
  mutable playback_seconds : float;
  mutable playback_state : int;
  mutable playback_rate : float;
  mutable playback_wall_at : float;
  mutable player_poll_at : float;
  mutable http_video_fallback : bool;
  mutable local_media : bool;
  mutable local_media_committed : bool;
  mutable source_rejected : bool;
  mutable cache_bypass_requested : bool;
  mutable load_generation : int;
  mutable browser_token : (string * int) option;
  mutable browser_node : int option;
  mutable browser_request : [ `Idle | `Loading of string | `Stopped ];
  mutable browser_committed : string;
  mutable browser_presented : bool;
  mutable browser_toolbar : browser_toolbar option;
  mutable browser_command : string;
  mutable browser_min_width : float;
}

type t = {
  env : env;
  states : (int, state) Hashtbl.t;
  browser_keys : (string * int, int) Hashtbl.t;
  pending_seeks : (int, int) Hashtbl.t;
  mutable next_browser_key : int;
  mutable frame_index : int;
  mutable backend_error : string;
  mutable passive_paints : int;
  mutable input_capture : bool;
  mutable painted : state list;
  mutable focused : state option;
  mutable window_focused : bool;
  mutable pressed : (state option * int list) option;
  mutable pointer : float * float;
}

val create : env -> t
val with_passive_paints : t -> (unit -> 'a) -> 'a
val passive_painting : t -> bool
val count : t -> int
val ids : t -> int list
val begin_frame : t -> unit
val local_media_failed : t -> int -> string -> bool
val is_media_keyboard_transport : Lui_store.t -> int -> bool
val keyboard_media_control :
  t -> int -> [< `Navigate of Lui_elements.navigation | `Toggle ] -> bool
val mute_media_control :
  t ->
  int -> string -> [< `Read | `Toggle > `Toggle ] -> (bool -> unit) -> unit
val set_input_capture : t -> bool -> unit
val forward_sdl_event :
  t ->
  hit_path:(x:float -> y:float -> int list) ->
  Lui_sdl3.Event.t -> Lui_sdl3.Event.event -> bool
val focus_browser : t -> int -> unit
val focus_page : t -> int -> bool
val clear_focus : t -> unit
val has_keyboard_focus : t -> bool
val text_input_area : t -> ((int * int * int * int) * bool) option
val paint :
  t ->
  Lui_paint.ctx ->
  Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list
val paint_video :
  t ->
  string ->
  Lui_paint.ctx ->
  Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list
val paint_audio :
  t ->
  string ->
  Lui_paint.ctx ->
  Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list
val seek_youtube : t -> int -> int -> unit
val playback_time : t -> int -> Runtime.video_timestamp
val pump : t -> Lui_store.t -> int list
val end_frame : t -> Lui_store.t -> unit
val destroy_all : t -> unit
val state_for : t -> int -> content -> state
val enter_viewport : state -> unit
val ensure : t -> state -> string -> content -> local_path:string option -> pin_host:string option -> frame:Lui_webview.rect -> clipped:Lui_webview.rect -> unit
val hide : t -> state -> unit
val leave_viewport : t -> state -> unit
val browser_event_sink : (int -> string -> string -> string -> unit) ref
val paint_browser :
  t -> Lui_paint.ctx ->
  Lui_store.t -> Lui_store.node -> Lui_scene.rect -> Lui_scene.op list
