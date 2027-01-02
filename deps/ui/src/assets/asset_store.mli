type pfs
external pfs_read
  :  pfs
  -> string
  -> Js.Typed_array.Uint8Array.t Js.Promise.t = "readFile" [@@mel.send]
external pfs_unlink : pfs -> string -> unit Js.Promise.t = "unlink"
  [@@mel.send]
external subtle_digest
  :  Js.Json.t
  -> string
  -> Js.Typed_array.ArrayBuffer.t
  -> Js.Typed_array.ArrayBuffer.t Js.Promise.t = "digest" [@@mel.send]
type text_encoder
val utf8_bytes : string -> Js.Typed_array.Uint8Array.t
val upload_body : Js.Typed_array.Uint8Array.t -> Fetch.BodyInit.t
type bitmap
type canvas
type canvas_context
val publish_image_variants :
  mime:string ->
  Js.Typed_array.Uint8Array.t ->
  (int * int * Js.Typed_array.Uint8Array.t) list Js.Promise.t
val sdk_graph_path : string -> string
val asset_dir : string -> string
val url_cache : (string * string, string) Hashtbl.t
val media_signals : (string * string, string Signal.state) Hashtbl.t
val cache_key : string -> string -> string * string
val on_asset_written : (repo:string -> name:string -> unit) ref
val write_asset :
  repo:string ->
  name:string -> u8:Js.Typed_array.Uint8Array.t -> unit Js.Promise.t
val write_asset_path :
  repo:string ->
  path:string -> u8:Js.Typed_array.Uint8Array.t -> unit Js.Promise.t
val list_assets : repo:string -> path:string -> string array Js.Promise.t
type asset_file_entry = { af_name : string; af_ctime_ms : float option }
val list_asset_files : repo:string -> asset_file_entry array Js.Promise.t
val read_asset :
  repo:string -> name:string -> Js.Typed_array.Uint8Array.t Js.Promise.t
val backup_entries : repo:string -> include_file:(string -> bool) -> (string * string) list Js.Promise.t
val clear_url : repo:string -> name:string -> unit
val clear_repo_urls : repo:string -> unit
val delete_asset : repo:string -> name:string -> unit Js.Promise.t
val response_binary : Fetch.Response.t -> string Js.Promise.t
val sha256_hex : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
val object_url :
  repo:string -> name:string -> mime:string -> string Js.Promise.t
val validate_restore_paths : repo:string -> string list -> unit Js.Promise.t
