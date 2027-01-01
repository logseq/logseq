type pfs = string
val asset_dir : string -> string
val asset_path : string -> string -> string
val publish_resource_context : repo:string -> unit
val write_file :
  pfs -> string -> Js.Typed_array.Uint8Array.t -> unit Js.Promise.t
val unlink : pfs -> string -> unit Js.Promise.t
val response_binary : Fetch.Response.t -> string Js.Promise.t
val sha256_hex : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
val utf8_bytes : string -> bytes
val upload_body : bytes -> Fetch.BodyInit.t
val read_asset : repo:string -> name:string -> bytes Js.Promise.t
val publish_image_variants :
  mime:string -> bytes -> (int * int * bytes) list Js.Promise.t
val write_asset : repo:string -> name:string -> u8:bytes -> unit Js.Promise.t
val write_asset_path : repo:string -> path:string -> u8:bytes -> unit Js.Promise.t
type asset_file_entry = { af_name : string; af_ctime_ms : float option }
val list_asset_files : repo:string -> asset_file_entry array Js.Promise.t
val delete_asset : repo:string -> name:string -> unit Js.Promise.t
val clear_repo_urls : repo:string -> unit
val install_image_variant_encoder : (mime:string -> size:int -> bytes -> (int * bytes) option) -> unit
val sdk_graph_path : string -> string
val graph_dir : string -> string
val validate_restore_paths : repo:string -> string list -> unit Js.Promise.t
