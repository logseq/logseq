module D = Web_dom
type lib_state = Idle | Loading | Ready | Failed
val katex_register_pending : string -> bool -> unit
val embeds_input_capture_hook : (bool -> unit) ref
val ensure : unit -> unit
val inject_script : string -> unit Js.Promise.t
val register_youtube : D.el -> unit
val video_timestamp : unit -> Runtime.video_timestamp
