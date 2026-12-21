val embeds_input_capture_hook : (bool -> unit) ref
val video_timestamp : unit -> Runtime.video_timestamp
val ensure : unit -> unit
val youtube_seek_hook : (int -> int -> unit) ref
val youtube_time_hook : (int -> Runtime.video_timestamp) ref
