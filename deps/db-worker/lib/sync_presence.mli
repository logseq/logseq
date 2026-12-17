(** Sync status payloads and online-presence bookkeeping. *)

val current_client : string -> Sync_state.client option

val sync_counts :
  get_missing_asset_upload_files:(string -> Wire.t list) ->
  latest_remote_tx:(string, int) Hashtbl.t ->
  latest_remote_checksum:(string, string) Hashtbl.t ->
  string -> Wire.t option

val rtc_state_payload :
  sync_counts:(string -> Wire.t option) -> Sync_state.client -> Wire.t

val set_ws_state :
  broadcast:(Sync_state.client -> unit) ->
  Sync_state.client -> Sync_state.ws_state -> unit

val update_online_users :
  broadcast:(Sync_state.client -> unit) ->
  Sync_state.client -> Db_sync_coerce.user_presence_message list -> unit

val update_user_presence :
  broadcast:(Sync_state.client -> unit) ->
  Sync_state.client -> user_id:string -> editing_block_uuid:string option -> unit
