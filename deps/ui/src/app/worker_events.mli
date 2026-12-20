val reset_rtc : unit -> unit
val dispatch : string -> Wire.t -> unit
val init : unit -> unit
val ui_busy : now:float -> last_fire:float -> bool
val last_ui_input_ms : float ref
val edit_input_idle_ms : float
val edit_reload_min_ms : float
