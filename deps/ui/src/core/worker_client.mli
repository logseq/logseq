val supports_markdown_mirror : unit -> bool
exception Worker_stopped
val rejection : Js.Promise.error -> exn
type message_handler = string -> Wire.t -> unit
type t = {
  invoke_fn : string -> Wire.t list -> Wire.t Js.Promise.t;
  mutable on_message : message_handler;
  dead : string Js.Promise.t;
}
type global
external global_this : global = "globalThis"
type sink = { mutable emit : message_handler; }
val notify_worker_failure : (unit -> unit) ref
val set_global : string -> 'a -> unit
val register_api :
  string -> (Wire.t list -> Wire.t Js.Promise.t) -> unit
val invoke : t -> string -> Wire.t list -> Wire.t Js.Promise.t
val invoke1 : t -> string -> Wire.t -> Wire.t Js.Promise.t
val invoke2 : t -> string -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
val recover_validation_error : 'a -> 'b -> 'b
val recover_notification_rejection : unit Js.Promise.t -> unit Js.Promise.t
type publishing_api
val memory_open : string -> string -> unit Js.Promise.t
module Pending_calls :
  sig
    type t = {
      mutable failure : exn option;
      mutable next_id : int;
      pending : (int, exn -> unit) Hashtbl.t;
    }
    val create : unit -> t
    val invoke : t -> (unit -> 'a Js.Promise.t) -> 'a Js.Promise.t
    val fail : t -> exn -> unit
  end
val create : unit -> t
