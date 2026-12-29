val supports_markdown_mirror : unit -> bool
exception Worker_stopped
val rejection : Js.Promise.error -> exn
type message_handler = string -> Wire.t -> unit
type t = {
  invoke_fn : string -> Wire.t list -> Wire.t Js.Promise.t;
  mutable on_message : message_handler;
  dead : string Js.Promise.t;
}
val register_api : string -> (Wire.t list -> Wire.t Js.Promise.t) -> unit
val invoke : t -> string -> Wire.t list -> Wire.t Js.Promise.t
val await_idle : unit -> unit Js.Promise.t
val recover_validation_error :
  (unit -> 'a Js.Promise.t) -> 'a Js.Promise.t -> 'a Js.Promise.t
val recover_notification_rejection : unit Js.Promise.t -> unit Js.Promise.t
val notify_worker_failure : (unit -> unit) ref
val create : unit -> t
val json_field : string -> Js.Json.t -> Js.Json.t option
val set_global : string -> 'a -> unit
val inflight_reads : (string, Wire.t Js.Promise.t) Hashtbl.t
