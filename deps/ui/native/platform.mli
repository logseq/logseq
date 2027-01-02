val publishing : unit -> bool
val desktop : bool
val read_app_log : ([ `Native | `Worker of string ] -> (string, unit) result) option
val supports_chats : unit -> bool
val text_width :
  font_family:string -> font_size:string -> string list -> float option
val parses_url : string -> bool
val is_file_url : string -> bool
val media_url : 'a -> 'a
val global_config_contents : unit -> string option Js.Promise.t
val native_system : string
external process_id : int -> int = "logseq_native_process_id"
val asset_path : string -> string
val resource_url : string -> string
val file_uri_path : Uri.t -> string
val host_request : (string -> unit) ref
val request_host : string -> string -> unit
val update_native_performance : Ui_services.native_performance_sample -> unit
val app_support_dir : unit -> string
val state_file : unit -> string
val deferred_preferences_file : unit -> string
val auth_token_keys : string list
val auth_tokens : (string * string) list ref
val auth_managed : bool ref
val state_exists : unit -> bool
val deferred_preferences_exist : unit -> bool
exception Incompatible_auth_record
exception Credential_storage_error of string
exception Credential_storage_unsupported
val auth_tokens_of_json :
  [> `Assoc of (string * [> `Null | `String of string ]) list ] ->
  (string * string) list
val parse_auth_record : string -> (string * string) list
val legacy_auth_tokens : unit -> (string * string) list
val mkdir_p : string -> unit
val reload_state_unlocked : unit -> unit
val load_state : unit -> unit
val with_file_lock : string -> (unit -> 'a) -> 'a
val write_atomic_file : string -> string -> string -> unit
val with_state_lock : (unit -> 'a) -> 'a
val save_state_strict : unit -> unit
val save_state : unit -> unit
val storage_unquote : string -> string
val storage_quote : string -> string
val set_document_title : string -> unit
val local_storage_get : string -> string option
val unmigrated_legacy_tokens : unit -> bool
val preferences_changed : (unit -> unit) ref
val local_storage_set : string -> string -> unit
val local_storage_remove : string -> unit
val session_storage_get : string -> string option
val session_storage_set : string -> string -> unit
val clipboard_write_id : int ref
val clipboard_writes :
  (string, unit Ui_task.t * (unit -> unit) * (exn -> unit)) Hashtbl.t
val clipboard_write_text : string -> unit Ui_task.t
val clipboard_write_rich_text : text:string -> html:string -> unit Ui_task.t
val base64_encode : string -> string
val clipboard_write_image_png : bytes -> unit Ui_task.t
val note_clipboard_write :
  [> `Assoc of (String.t * [> `Bool of bool | `String of string ]) list ] ->
  unit
val cancel_clipboard_writes : unit -> unit
type clipboard_read_result =
  Platform_native.clipboard_read_result = {
  text : string;
  logseq : string option;
}
val clipboard_read_text : unit -> string Ui_task.t
val clipboard_read_blocks : unit -> string option Ui_task.t
val note_clipboard_result : (clipboard_read_result, exn) result -> unit
val lang : string ref
val body_set_data : string -> string -> unit
val history_snapshot : unit -> string
val location_hash : unit -> string
val set_location_hash : string -> unit
val can_history_back : unit -> bool
val can_history_forward : unit -> bool
val location_search : unit -> string
val set_location_search : string -> unit
val on_hash_change : (unit -> unit) -> unit
val query_param : string -> string option
val hash_query_param : string -> string option
val replace_url_fragment : string -> unit
val history_back : unit -> unit
val history_forward : unit -> unit
val notify_navigate : unit -> unit
val theme_mode : unit -> string
val preferred_lang : unit -> string
val document_refresh : (unit -> unit) option ref
val doc_reload : unit -> unit
val install_ui_services :
  paints_caret:bool ->
  assert_owner:(unit -> unit) ->
  request_flush:(unit -> unit) ->
  dom:Ui_services.dom ->
  timers:Ui_services.timers -> files:Ui_services.files -> unit
exception Keychain_access_required
exception Keychain_access_cancelled
type credential_storage_tier =
  | Os_encrypted
  | Basic_text
  | Unsupported
val credential_storage_tier_to_string : credential_storage_tier -> string
val credential_storage_tier_of_string : string -> credential_storage_tier
val note_keychain_result :
  [> `Assoc of (string * [> `String of string ]) list ] -> unit
val cancel_keychain_requests : unit -> unit
val keychain_request : string -> Wire.t -> Wire.t Js.Promise.t
type saved_auth_recovery =
    Request_access
  | Migrate_legacy of (string * string) list
val has_saved_auth_recovery : unit -> bool
val restore_auth : unit -> (unit, unit) result Js.Promise.t
val restore_saved_auth : unit -> (bool, unit) result Js.Promise.t
val save_auth_tokens : string -> string -> string -> unit Js.Promise.t
val clear_auth_tokens : unit -> unit Js.Promise.t
val load_dict_file : string -> string Js.Promise.t
val console_error : 'a -> unit
val edit_units : [> `Bytes ]
val perf_mark : string -> unit
val error_inner : exn -> exn
val window_listeners : (string, (Js.Json.t -> unit) list) Hashtbl.t
val capture_listeners : (string, (Js.Json.t -> unit) list) Hashtbl.t
val last_click_ms : float ref
val add_event_listener :
  ?capture:bool -> string -> (Js.Json.t -> unit) -> unit
val add_document_listener :
  ?capture:bool -> string -> (Js.Json.t -> unit) -> unit
val on_document_event : string -> (Js.Json.t -> unit) -> unit
val pre_dispatch_hook : (Js.Json.t -> unit) ref
val post_dispatch_hook : (string -> Js.Json.t -> unit) ref
type dom_handler = {
  dh_events : string;
  dh_fn : string -> string option -> unit;
}
val register_dom_handler :
  int -> events:string -> (string -> string option -> unit) -> unit
val unregister_dom_handlers : int -> unit
val request_stop : unit -> unit
val default_prevented : bool ref
val request_prevent : unit -> unit
val dom_parent_of : (int -> int option) ref
val dom_handler_aliases : (int -> int list) ref
val event_target_of : (int -> Js.Json.t option) ref
val center_x : (int -> float) ref
val text_selection : ([ `Current | `At of float * float | `Copy ] -> string option) ref
val select_all_text : (unit -> unit) ref
val clear_text_selection : (unit -> unit) ref
val dom_target_at : (float -> float -> Js.Json.t option) ref
val scroll_top_of : (string -> float option) ref
val native_drag : unit -> bool
val native_block_controls : unit -> bool
val css_transform_icons : unit -> bool
val emit_event : string -> Js.Json.t -> unit
val copy_to_clipboard : string -> unit
val open_url : string -> unit
val decode_uri : string -> string
val decode_graph_dir_name : string -> string option
type invalid_graph_name_reason =
  | Name_too_long
  | Db_version_prefix
  | Reserved_name

val validate_graph_name : string -> invalid_graph_name_reason option
val encode_uri_component : string -> string
val encode_utf8_bytes : 'a -> 'a
val decode_utf8_bytes : ?preserve_bom:'a -> 'b -> 'b
val is_mac : unit -> bool
val sample_online : unit -> bool option
val online : unit -> bool
val document_visible : unit -> bool
val dev_build : bool
val json_parse : string -> Js.Json.t
val json_prop : Js.Json.t -> string -> Js.Json.t
val payload_str : string option -> string -> string
val rtc_test_mode : unit -> bool
val random_uuid : unit -> string
type pfs = string
val pfs_handle : unit -> string option
val pfs_ensure_dir : pfs -> string -> unit Js.Promise.t
val pfs_write_file :
  pfs -> string -> Js.Typed_array.Uint8Array.t -> unit Js.Promise.t
val sha256_hex : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
val strip_db_prefix : string -> string
val dispatch : string -> Js.Json.t -> unit
val get_attribute : Js.Json.t -> string -> string option
val text_width_hook : (font_family:string -> font_size:string -> string list -> float option) ref
val dom_handlers : (int, dom_handler list) Hashtbl.t
val keychain_pending :
  (string, string * (string option * credential_storage_tier -> unit) * (exn -> unit) * bool) Hashtbl.t
val secret_operation_with_tier :
  operation:string ->
  service:string ->
  account:string ->
  ?interactive:bool ->
  ?value:string ->
  ?unsupported_as_none:bool ->
  ?allow_basic_fallback:bool ->
  unit ->
  (string option * credential_storage_tier) Js.Promise.t
val secret_operation :
  operation:string ->
  service:string ->
  account:string ->
  ?interactive:bool ->
  ?value:string ->
  ?unsupported_as_none:bool ->
  ?allow_basic_fallback:bool ->
  unit ->
  string option Js.Promise.t
val saved_auth_recovery : saved_auth_recovery option ref
val native_performance_listeners : (int, Ui_services.native_performance_sample -> unit) Hashtbl.t
val event_listed : string -> string -> bool
val hash_ref : string ref
val back_stack : string list ref
val fwd_stack : string list ref
val hash_change_fns : (unit -> unit) list ref
