val cognito_url : string
val client_id : string
val oauth_token_url : string
val http_base : unit -> string
val db_sync_config : unit -> Wire.t
val set_sync_config : unit -> Wire.t Js.Promise.t
val sync_app_state : string option -> Wire.t Js.Promise.t
val request_init :
  string ->
  ?body:Fetch.bodyInit ->
  method_:Fetch.requestMethod -> unit -> Fetch.RequestInit.t
val authenticated_fetch :
  unit ->
  (?body:Fetch.bodyInit ->
   method_:Fetch.requestMethod -> string -> Fetch.response Js.Promise.t)
  Js.Promise.t
val list_remote_graphs : unit -> Wire.t Js.Promise.t
val should_start_hook : (string -> bool) ref
val start : string -> unit
val start_observed : string -> Wire.t Js.Promise.t
val stop : unit -> unit
val stop_observed : unit -> Wire.t Js.Promise.t
val ensure_rsa_keys : unit -> bool Js.Promise.t
val prepare_rsa_keys : unit -> bool Js.Promise.t
val download :
  schema_version:string option ->
  string -> string -> bool -> bool Js.Promise.t
