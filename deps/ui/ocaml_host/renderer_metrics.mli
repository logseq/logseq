type phase =
    Events
  | Mailbox
  | Patch_apply
  | Requests
  | Layout
  | Scene_build
  | Overlay
  | Raster
  | Surface_upload
  | Surface_present
  | Gpu_submit
  | Gpu_execute
  | Geometry
  | Accessibility
  | Active_frame
  | Loop_interval
  | Input_latency
  | Presentation_interval
val phases : (phase * string) list
type summary = {
  count : int;
  p50 : float;
  p95 : float;
  maximum : float;
  mean : float;
}
type phase_samples = {
  values : float array;
  formatted : string option array;
  indices : int array;
  scratch : int array;
  mutable used : int;
  mutable next : int;
  mutable total : int;
  mutable sum : float;
  mutable total_ms : float;
  mutable summary : summary option;
  mutable serialized_header : string option;
}
type process_memory = {
  footprint_bytes : int;
  peak_footprint_bytes : int;
  rss_bytes : int;
  window_visible : bool;
  width : int;
  height : int;
  pixel_width : int;
  pixel_height : int;
}
type t = {
  mutable process_memory : process_memory option;
  mutable raster_background_domains : int;
  mutable key_downs : int;
  mutable enter_downs : int;
  mutable text_commits : int;
  mutable text_bytes : int;
  mutable presentation_seen : int;
  mutable gpu_submitted : int;
  mutable gpu_busy_skips : int;
  phases : (phase * phase_samples) list;
  export_buffer : Buffer.t;
  samples : float array;
  work_samples : phase_samples;
  mutable work_sorted : bool;
  mutable count : int;
  mutable cursor : int;
  mutable presented : int;
  mutable started : float;
  mutable fps : float option;
  mutable frame_ms : float;
  mutable paint_ms : float;
  mutable layout_ms : float;
  mutable render_ms : float;
  mutable gpu_submit_ms : float;
  mutable populate_ms : float;
  mutable event_ms : float;
  mutable input_latency_ms : float;
  mutable missed : int;
  mutable panel_open : bool;
  mutable panel_sample : (int * float option * string list) option;
  mutable input_at : float option;
  mutable layout_count : int;
  mutable patch_ops : int;
  mutable event_count : int;
  mutable pump_ms : float;
}
val target_fps : float
val panel_generation : now:float -> int
val panel_due : t -> now:float -> last_render:float -> bool
val next_deadline : previous:float -> now:float -> float
val frame_due : vsync:bool -> deadline:'a -> now:'a -> bool
val idle_timeout : dirty:bool -> now:float -> last_busy:float -> int option
val create : now:float -> t
val note_key : t -> string -> unit
val note_text : t -> string -> unit
val record_phase : t -> phase -> float -> unit
val render_overlay :
  t -> now:(unit -> float) -> prepare:(unit -> 'a) -> (unit -> 'b) -> 'b
val record_presentation_samples : t -> total:int -> float array -> unit
val phase_summary : t -> phase -> summary
val snapshot : t -> now:float -> string
val write_snapshot : out_channel -> t -> now:float -> unit
val record_present : t -> now:float -> work_ms:float -> unit
val percentile : t -> float -> float
val sample_panel :
  t -> generation:int -> (unit -> string list) -> string list
val toggle_panel : t -> unit
val content_width : t -> float -> float
val reset_display_count : t -> now:float -> presented:int -> unit
val record_display_count : t -> now:float -> presented:int -> unit
val frame_budget_ms : float
val record_present_frame : t -> now:float -> work_ms:float -> presented:bool -> unit
