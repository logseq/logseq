val wakeup_event_code : int
val note_wakeup_event_consumed : unit -> unit
val wakeup : unit -> unit
val take_requests : unit -> string list
val take_matching_requests : (string -> bool) -> string list
val pending_wakeup : bool Atomic.t
external notify_event_loop : unit -> bool = "logseq_native_notify_event_loop"
