val ( let* ) : 'a Js.Promise.t -> ('a -> 'b Js.Promise.t) -> 'b Js.Promise.t
val dev_build : bool
val keychain_request : 'a -> 'b -> Wire.t Js.Promise.t
val restore_auth : unit -> (unit, 'a) result Js.Promise.t
val has_saved_auth_recovery : unit -> bool
val restore_saved_auth : unit -> (bool, 'a) result Js.Promise.t
type loc
external published_db : string option = "logseq_db"
  [@@mel.scope "globalThis"] [@@mel.return nullable]
external published_state : string option = "logseq_state"
  [@@mel.scope "globalThis"] [@@mel.return nullable]
val publishing : unit -> bool
val desktop : bool
val read_app_log : ([ `Native | `Worker of string ] -> (string, unit) result) option
val supports_chats : unit -> bool
val global_config_contents : unit -> 'a option Js.Promise.t
val text_width :
  font_family:string -> font_size:string -> string list -> float option
val load_dict_file : string -> string Js.Promise.t
external set_hash : loc -> string -> unit = "hash" [@@mel.set]
val set_location_hash : string -> unit
val location_hash : unit -> string
val location_search : unit -> string
val location_reload : unit -> unit
external location_origin : string = "location.origin"
external location_pathname : string = "location.pathname"
external local_storage_obj : Js.Json.t option = "localStorage"
  [@@mel.scope "globalThis"] [@@mel.return nullable]
val local_storage_get : string -> string option
val local_storage_set : string -> string -> unit
val local_storage_remove : string -> unit
val save_auth_tokens : string -> string -> string -> unit Js.Promise.t
val clear_auth_tokens : unit -> unit Js.Promise.t
val storage_unquote : string -> string
val storage_quote : string -> string
val session_storage_get : string -> string option
val session_storage_set : string -> string -> unit
external console_log : 'a -> unit = "log" [@@mel.scope "console"]
external console_error : 'a -> unit = "error" [@@mel.scope "console"]
external date_now_ms : unit -> float = "now" [@@mel.scope "Date"]
val edit_units : [> `U16 ]
external date_to_string : Js.Json.t -> string = "toLocaleString"
  [@@mel.send]
val date_to_localedate : Js.Json.t -> string
external make_date : float -> Js.Json.t = "Date" [@@mel.new]
val fmt_time : float -> string
val perf_mark : string -> unit
val perf_time : string -> (unit -> 'a) -> 'a
external error_message :
  Js.Promise.error -> string Js.Nullable.t = "message" [@@mel.get]
external error_inner : Js.Promise.error -> 'a = "_1" [@@mel.get]
external error_obj : Js.Promise.error -> Js.Json.t = "%identity"
type url_search_params
val query_param : string -> string option
val hash_query_param : string -> string option
val parses_url : string -> bool
val is_file_url : string -> bool
val open_url : string -> unit
val on_hash_change : (unit -> unit) -> unit
external add_window_listener : string -> (Js.Json.t -> unit) -> unit
  = "addEventListener" [@@mel.scope "window"]
val replace_url_fragment : string -> unit
external remove_window_listener : string -> (Js.Json.t -> unit) -> unit
  = "removeEventListener" [@@mel.scope "window"]
external history_back : unit -> unit = "back" [@@mel.scope "history"]
external history_forward : unit -> unit = "forward" [@@mel.scope "history"]
val clipboard_write_blob : Webapi.Blob.t -> unit Js.Promise.t
external clipboard_write_text : string -> unit Js.Promise.t = "writeText"
  [@@mel.scope ("navigator", "clipboard")]
external clipboard_read_text : unit -> string Js.Promise.t = "readText"
  [@@mel.scope ("navigator", "clipboard")]
type clipboard_item
external clipboard_item_constructor : clipboard_item Js.Undefined.t = "ClipboardItem"
  [@@mel.scope "globalThis"]
external has_supports : (string -> bool) Js.Undefined.t = "supports"
  [@@mel.scope "ClipboardItem"]
external clipboard_read : unit -> clipboard_item array Js.Promise.t = "read"
  [@@mel.scope ("navigator", "clipboard")]
external clipboard_blob : string array -> string Js.Dict.t -> Webapi.Blob.t
  = "Blob" [@@mel.new]
val has_clipboard_item : unit -> bool
val supports_logseq_clipboard : unit -> bool
val clipboard_write_blocks :
  cut:bool -> Ui_services.block_clipboard Js.Promise.t -> unit Js.Promise.t
val clipboard_read_blocks : unit -> string option Js.Promise.t
val copy_to_clipboard : string -> unit
external decode_uri : string -> string = "decodeURIComponent"
type invalid_graph_name_reason =
  | Name_too_long
  | Db_version_prefix
  | Reserved_name

val validate_graph_name : string -> invalid_graph_name_reason option
val decode_graph_dir_name : string -> string option
external encode_uri_component : string -> string = "encodeURIComponent"
val media_url : string -> string
val json_prop : Js.Json.t -> string -> Js.Json.t
val emit_event : string -> Js.Json.t -> unit
type text_encoder
type text_decoder
external text_encoder : unit -> text_encoder = "TextEncoder" [@@mel.new]
external encode_text : text_encoder -> string -> Js.Typed_array.Uint8Array.t =
  "encode" [@@mel.send]
val encode_utf8_bytes : string -> string
val decode_utf8_bytes : ?preserve_bom:bool -> string -> string
val register_dom_handler :
  int -> events:string -> (string -> string option -> unit) -> unit
val unregister_dom_handlers : int -> unit
val native_drag : unit -> bool
val native_block_controls : unit -> bool
val css_transform_icons : unit -> bool
val set_document_title : string -> unit
val is_mac : unit -> bool
val user_agent : unit -> string
val language : unit -> string
val desktop_os : unit -> bool
external json_parse : string -> Js.Json.t = "parse" [@@mel.scope "JSON"]
val payload_str : string option -> string -> string
val payload_str_opt : string option -> Js.Dict.key -> string option
val payload_bool : string option -> string -> bool
val payload_num : string option -> string -> float
val rtc_test_mode : unit -> bool
val online : unit -> bool
external random_uuid : unit -> string = "randomUUID"
  [@@mel.scope "crypto"]
type pfs
val pfs_handle : unit -> pfs option
val pfs_with_writer :
  pfs -> string -> ((Js.Typed_array.Uint8Array.t -> unit Js.Promise.t) -> 'a Js.Promise.t) ->
  'a Js.Promise.t
val pfs_write_file :
  pfs -> string -> Js.Typed_array.Uint8Array.t -> unit Js.Promise.t
type subtle
external crypto_subtle : subtle = "subtle" [@@mel.scope "crypto"]
external crypto_digest :
  subtle -> string -> Js.Typed_array.Uint8Array.t
  -> Js.Typed_array.ArrayBuffer.t Js.Promise.t = "digest" [@@mel.send]
val pfs_ensure_dir : pfs -> string -> unit Js.Promise.t
val sha256_hex : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
val strip_db_prefix : string -> string
