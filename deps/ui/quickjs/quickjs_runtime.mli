type t

(** All operations, including explicit [close], belong to the creating native thread.
    Pumping executes at most 32 jobs per turn, with a 5ms interrupt budget.
    Queue memory is bounded by the runtime heap, not a hard job-count limit.
    Typed invocation failures retire only that invocation. Cancellation and
    resource exhaustion remain terminal because the bridge cannot prove the
    activation is quiescent; explicit [close], unload, or a failed initial
    load/activation also retires the instance. *)
val create : Plugin_broker.t -> Plugin_broker.session -> (t, Plugin_protocol.error) result
val load : t -> source:string -> (Plugin_protocol.callback_id, Plugin_protocol.error) result
val project_with_budget : t -> Plugin_protocol.callback_id -> seconds:float -> Json.t -> Json.t option
val project : t -> Plugin_protocol.callback_id -> Json.t -> Json.t option
val invoke_command : t -> Plugin_broker.invocation -> Plugin_protocol.callback_id ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
val event_callback : t -> int -> (Plugin_protocol.callback_id, Plugin_protocol.error) result
val retire_service : t -> Plugin_broker.invocation -> unit
val service_exports : t -> (string * Plugin_protocol.callback_id) list
val invoke_event : ?service_result:Json.t option ref -> t -> Plugin_broker.invocation -> Plugin_protocol.callback_id -> Json.t ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
val invoke_read_only : t -> Plugin_broker.invocation -> Plugin_protocol.callback_id ->
  (unit, Plugin_protocol.error) result Ui_task.t

(** Drives one bounded turn: pending host requests are served and pending jobs
    are executed up to the runtime's slice. Returns [true] when the engine still
    holds jobs that a later turn can run, so the owner should pump again as soon
    as it yields. [false] means the activation is waiting for a host reply or has
    settled. *)
val pump : t -> bool

(** Owner hook invoked when a host reply settles a pending request. A runtime
    waiting on the host cannot advance by itself, so the owner must pump instead
    of waiting for its backstop turn. *)
val set_wake : t -> (unit -> unit) -> unit

(** Live host callbacks the plugin still holds. The runtime reuses released
    slots, so callers can assert that a surface re-render handed its unused
    slots back instead of hoarding them. *)
val callback_count : t -> int
val close : t -> unit
