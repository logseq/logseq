module T = I18n
val repos : unit -> string list
val snapshot : string -> string Js.Promise.t
val zip_options : Wire.t
val zip_asset_filter : Wire.t -> string -> bool
type transfer = Downloading of string | Uploading of string
val active_transfer : transfer option ref
val transfer_signal :
  scheduler:Signal.scheduler -> transfer option Signal.signal
val invalid_chars : string -> char list
val invalid_name : string -> bool
val warn_invalid_name : string -> unit
val is_demo : string -> bool
val short_name : string -> string
val resolve_link : uuid_of:(string -> string option) -> string list -> string -> string option
val importing_file_graphs : (string, unit) Hashtbl.t
type remote_graph = {
  name : string;
  uuid : string;
  e2ee : bool;
  role : string;
  ready : bool;
  schema_version : string option;
  created_at : float option;
}
val remote_cache : (unit ref * remote_graph list) option ref
val remote_loading : unit -> bool
val remote_graphs : unit -> remote_graph list
val already_exists : string -> bool
val publish_remote_graphs : unit -> unit
val run_remote_removal :
  remove:(unit -> bool Js.Promise.t) ->
  on_result:(bool -> unit Js.Promise.t) -> unit Js.Promise.t
val set_remote_graphs : remote_graph list -> unit
val cached_remote_graphs_signal :
  Lui_ui.ui_context -> remote_graph list option Signal.signal
val remote_graphs_signal :
  Lui_ui.ui_context -> remote_graph list Signal.signal
val remote_loading_signal : Lui_ui.ui_context -> bool Signal.signal
val remote_failed_signal : Lui_ui.ui_context -> bool Signal.signal
val list_remote_graphs : unit -> remote_graph list Js.Promise.t
val ensure_remote_graphs : unit -> unit
val removable_from : string -> string list -> bool
val removable : string -> bool
val meta_last_seen : string -> float option
val on_repos_changed : (unit -> unit) ref
val refresh : ?notify:bool -> unit -> string list Js.Promise.t
val navigate_journal : ?drain:bool -> string -> unit Js.Promise.t
val create_remote : string -> bool -> string Js.Promise.t
val download_remote : remote_graph -> unit Js.Promise.t
val remember_open : string -> unit
val register_pending_auto_open : string -> int
val finish_pending_auto_open : string -> int -> unit
val is_pending_auto_open : string -> int -> bool
val delete_graph : string -> unit Js.Promise.t
val ask_delete : string -> unit
val ask_delete_remote :
  name:string ->
  uuid:string ->
  repo:string option ->
  refresh:(unit -> unit) ->
  unit
val ask_upload :
  ?initial_e2ee:bool -> ?after_upload:(unit -> unit) -> string -> unit
val delete_remote_http : string -> bool Js.Promise.t
val transfer_state : transfer option Signal.state option ref
val set_transfer : transfer option -> unit
val upload : graph_e2ee:bool -> string -> unit Js.Promise.t
val remote_views : remote_graph list option Signal.state list ref
val nav_req : int ref
val with_transfer : transfer -> on_error:(Js.Promise.error -> unit) -> (unit -> unit Js.Promise.t) -> unit Js.Promise.t
val remember_graph_uuid : string -> string -> unit
val on_cloud_graph : (repo:string -> uuid:string -> unit) ref
