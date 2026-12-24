val apply_storage_env : unit -> unit
val pick_graph : string list -> string Js.Promise.t
val ensure_today_journal : string -> unit Js.Promise.t
val published_boot : (unit -> unit Js.Promise.t) ref
val capture_preference : string
val switch_capture : set_busy:(bool -> unit) -> string -> unit
type window = Main | Quick_capture of string option | Settings of string
val run : ?window:window -> unit -> unit Js.Promise.t
