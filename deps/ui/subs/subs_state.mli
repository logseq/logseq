val current_page : Model.page option ref
val current_journals : Model.page list ref
val journal_item_key : Model.page -> string
val journals_sig : Signal.scheduler -> Model.page array Signal.state
val current_repo : string option ref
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
val load_gen : int ref
val after_page_load : (string * (unit -> unit)) option ref
val on_page_loaded : string -> (unit -> unit) -> unit
type watch = { w_all : bool; w_tags : string list; w_keys : Wire.t list; }
val watch_all : watch
val watch_tags : string list -> watch
type sync_sub = { mutable watch : watch; run : Wire.t list -> unit; }
val sync_subs : sync_sub list ref
val on_sync : ?watch:watch -> (Wire.t list -> unit) -> sync_sub
val off_sync : sync_sub -> unit
val set_watch : sync_sub -> watch -> unit
val watch_key : string -> Wire.t -> Wire.t
val watch_key_uuid : string -> string -> Wire.t
val key_tag : Wire.t -> string option
val graph_changed_hook : (unit -> unit) ref
val graph_config_dirty_gen : int ref
val mark_graph_config_dirty : unit -> unit
val run_sync_subs : Wire.t list -> unit
val current_route : Model.route option ref
val current_graph_uuid : string option ref
val nav_hash : string -> string
val sync_hash_graph_id : unit -> unit
val nav_user_initiated : bool ref
val mark_nav : unit -> unit
val take_nav_mark : unit -> bool
val on_navigate : (Model.route option -> unit) ref
type app_hooks = {
  mutable on_graph_opened : string -> unit;
  mutable rtc_graph_ready : string -> unit;
  mutable nav_load_done : unit -> unit;
  mutable refresh_journal_side : Model.page -> unit;
  mutable refresh_after_ops : unit -> unit Ui_task.t;
  mutable refresh_property_areas : unit -> unit Ui_task.t;
  mutable refresh_property_areas_affected : Wire.t list -> unit Ui_task.t;
  mutable plugin_event : string -> Json.t -> unit;
}
val i18n : (string -> string) ref
val app_hooks : app_hooks
val task_of_promise : 'a Js.Promise.t -> 'a Ui_task.t
val promise_of_task : 'a Ui_task.t -> 'a Js.Promise.t
val last_route_page : Model.page option ref
val page_items : (string, Model.block array Signal.state) Hashtbl.t
val journal_items : (string, Model.page Signal.state) Hashtbl.t
val journals_items : Model.page array Signal.state option ref
