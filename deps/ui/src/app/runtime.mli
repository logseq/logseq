val worker : Worker_client.t option ref
type video_timestamp = No_video | Player_pending | Playback_time of int
val video_timestamp : (unit -> video_timestamp) ref
val app_send : (Action.t -> bool) ref
val app_flush : (unit -> unit) ref
val read_model : (unit -> Model.t) ref
val model : unit -> Model.t
val model_source : Model.t Signal.signal option ref
val app_scheduler : Signal.scheduler option ref
val model_signal : unit -> Model.t Signal.signal
val repo : unit -> string
val short_graph_name : string -> string
val route : unit -> Model.route
val current_repo : string option ref
val current_page : Model.page option ref
val current_route : Model.route option ref
val current_journals : Model.page list ref
val reload_current_view : (unit -> unit Js.Promise.t) ref
type reload_origin = {
  reload_repo : string;
  reload_route : Model.route;
  reload_revision : int;
  reload_generation : int;
}
type reload_publication = {
  publication_origin : reload_origin;
  publication_generation : int;
  publication_revision : int;
}
type reload_result =
    Reload_published of reload_publication
  | Reload_unchanged of reload_origin
  | Reload_superseded
  | Reload_failed of { failure_message : Moji.t;
      failure_cause : Js.Promise.error option;
    }
type publication_receipt = Update.publication
val reload_current_view_owned :
  (reload_origin -> reload_result Js.Promise.t) ref
val refresh_after_ops_owned :
  (reload_origin -> reload_result Js.Promise.t) ref
val journals_load_more : (unit -> unit Js.Promise.t) ref
val refresh_page_side : (Model.page -> unit) ref
val rtc_log_handler : (Wire.t -> unit) ref
val rtc_stream_restored : (unit -> unit) ref
val refresh_full_text_queries : (unit -> unit) ref
type hooks = Subs_state.app_hooks
val hooks : Subs_state.app_hooks
val editor_popup_open : bool ref
val on_sync :
  ?watch:Subs_state.watch -> (Wire.t list -> unit) -> Subs_state.sync_sub
val off_sync : Subs_state.sync_sub -> unit
val graph_changed_hook : (unit -> unit) ref
val run_sync_subs : Wire.t list -> unit
val current_graph_uuid : string option ref
val nav_hash : string -> string
val sync_hash_graph_id : unit -> unit
val nav_user_initiated : bool ref
val mark_nav : unit -> unit
val take_nav_mark : unit -> bool
val load_gen : int ref
val capture_reload_origin : unit -> reload_origin option
val reload_origin_current : reload_origin -> bool
val advance_publication :
  reload_origin -> publication_receipt -> reload_origin option
val publication_current : reload_origin -> publication_receipt -> bool
val reload_result_current : reload_result -> bool
val remote_graph_gone : (string option -> unit) ref
val add_repo : (string -> unit) ref
val local_graph_gone : (string -> unit) ref
val on_navigate : (Model.route option -> unit) ref
val journal_item_key : Model.page -> string
val journals_sig : Signal.scheduler -> Model.page array Signal.state
val push_journals_items : Model.page list -> unit
val page_items_sig :
  Signal.scheduler ->
  scope:string ->
  puuid:string option -> Model.block array -> Model.block array Signal.state
val has_page_items : scope:string -> puuid:string option -> bool
val set_page_items :
  scope:string -> puuid:string option -> Model.block array -> unit
val push_page_items : Model.page -> unit
val clear_page_items : unit -> unit
val journal_page_sig :
  Signal.scheduler -> Model.page -> Model.page Signal.state
val push_journal_page : Model.page -> unit
val clear_journal_items : unit -> unit
val after_page_load : (string * (unit -> unit)) option ref
val on_page_loaded : string -> (unit -> unit) -> unit
val add_nav_load_done_listener : (unit -> unit) -> unit -> unit
val notify_nav_load_done : unit -> unit
val schedule_flush : ((unit -> unit) -> unit) ref
val flush_is_deferred : unit -> bool
val flush_now : unit -> unit
val publish_together : (unit -> 'a) -> 'a
val flush_pending : bool ref
val flush : unit -> unit
val signal_get : 'a Signal.state -> 'a
type scan_gate = {
  mutable sg_last_gen : int;
  mutable sg_structural : bool;
  mutable sg_last_time : float;
}
val scan_gate_interval : float
val scan_gate : unit -> scan_gate
val scan_gate_note_structural : scan_gate -> unit
val scan_gate_should : scan_gate -> gen:int -> now:float -> bool
val scan_gate_mark : scan_gate -> gen:int -> now:float -> unit
val dispatch_action : Action.t -> bool
val send : Action.t -> unit
val observe_appearance_buttons : Ui_services.ev -> unit
val install_appearance_guard : scope:Signal.scope -> unit
val dismiss_appearance : unit -> unit
val toggle_appearance : unit -> unit
val send_with_publication : Action.t -> Update.publication option
val whiteboard_cover_hints : (string, string) Hashtbl.t
val signal_set : 'a Signal.state -> 'a -> unit
val invoke : string -> Wire.t list -> Wire.t Js.Promise.t
val invoke1 : string -> Wire.t -> Wire.t Js.Promise.t
val invoke2 : string -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
val invoke3 : string -> Wire.t -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
