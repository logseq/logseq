(** Websocket URL construction, message validation, encoding, and reconnect helpers. *)

val ends_with : string -> string -> bool
val format_ws_url : string -> string -> string
val uri_encode : string -> string
val append_token : string -> string option -> string
val ws_open : Sync_state.ws_endpoint -> bool
val coerce_ws_server_message : Wire.t -> Db_sync_coerce.server_message option
val parse_transit : string -> (Wire.t * Wire.t) list -> string -> Wire.t
val reconnect_delay_ms :
  int -> base_delay_ms:int -> max_delay_ms:int -> jitter_ms:int -> int
val parse_message : string -> Wire.t option
val send : Sync_state.ws_endpoint -> Wire.t -> unit Db_worker_effect.t
