val native_system : string
val reduced_motion : (unit -> bool) ref
val is_mac : unit -> bool
external reveal_in_explorer : string -> unit = "logseq_native_reveal_in_explorer"
external process_id : int -> int = "logseq_native_process_id"
external process_exited : int -> bool = "logseq_native_process_exited"
val sample_online : unit -> bool option
val online : unit -> bool
val asset_path : string -> string
val resource_url : string -> string
val external_file_url : windows:bool -> string -> string
val file_uri_path : Uri.t -> string
val host_request : (string -> unit) ref
val request_host : string -> string -> unit
val update_native_performance : Ui_services.native_performance_sample -> unit
val console_error : 'a -> unit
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
val flush_preferences : unit -> unit
val local_storage_set : string -> string -> unit
val local_storage_remove : string -> unit
val content_zoom : unit -> float
val save_content_zoom : float -> unit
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
type clipboard_read_result = { text : string; logseq : string option; }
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
val ls : (string, string) Hashtbl.t
val hash_change_fns : (unit -> unit) list ref
val document_restart : (unit -> unit) option ref
val native_performance_listeners : (int, Ui_services.native_performance_sample -> unit) Hashtbl.t
val hash_ref : string ref
val back_stack : string list ref
val fwd_stack : string list ref
val hash_change_fns : (unit -> unit) list ref
