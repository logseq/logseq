val stream_cancelled_hook : (string -> int -> unit) ref
exception Stream_cancelled
type stream = {
  stream_id : int;
  stream_plugin : string;
  mutable stream_started : bool;
  mutable stream_cancelled : bool;
}
val cancel_plugin : string -> unit
type utf8_scan = Utf8_complete | Utf8_incomplete of int | Utf8_invalid
val install : emit:(string -> Json.t -> unit) -> unit
val emit_event : (string -> Json.t -> unit) ref
val fetch_stream : Plugin_protocol.plugin_id -> allow_private:bool -> Plugin_protocol.network_request -> (int * (unit -> unit), Plugin_protocol.error) result Ui_task.t
