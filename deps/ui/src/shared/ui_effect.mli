val alive : Signal.scope -> bool
val timeout : scope:Signal.scope -> int -> (unit -> unit) -> int
val interval : scope:Signal.scope -> int -> (unit -> unit) -> int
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
