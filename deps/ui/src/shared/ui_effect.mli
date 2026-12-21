val alive : Signal.scope -> bool
val timeout : scope:Signal.scope -> int -> (unit -> unit) -> int
val interval : scope:Signal.scope -> int -> (unit -> unit) -> int
val transition_progress :
  Lui_ui.ui_context -> duration_ms:int -> target:('a -> float) ->
  'a Signal.signal -> float Signal.signal
val task :
  scope:Signal.scope ->
  'a Ui_task.t -> ok:('a -> unit) -> error:(exn -> unit) -> unit
type 'a load = Loading | Ready of 'a | Failed of exn
val load :
  sched:Signal.scheduler ->
  scope:Signal.scope -> 'a Ui_task.t -> 'a load Signal.signal
type request = { mutable current : int; }
val request : unit -> request
val issue : request -> int
val is_current : request -> int -> bool
