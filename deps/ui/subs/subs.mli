type hooks = {
  reload : unit -> unit;
  refresh_page_side : Model.page -> unit;
  prune_overrides : string list -> unit;
  invalidate_pull_uuids : string list -> unit;
  invalidate_pull_caches : unit -> unit;
  fire_db_hooks : Wire.t -> unit;
  helpers_of : Model.page -> Page_delta.helpers;
  ui_busy : now:float -> last_fire:float -> bool;
  schedule : (unit -> unit) -> unit;
  publish_page : Model.page -> unit;
  publish_journals : Model.page list -> unit;
  refetch_page : Model.page -> Model.page option Ui_task.t;
  resync_editing : unit -> unit;
}
val install_hooks : hooks -> unit
val clear_pending_deltas : unit -> unit
val apply_pending : unit -> unit Ui_task.t
val on_stream_restored : unit -> unit
val note_local_default_view : string -> unit
val on_db_changes : Wire.t -> unit
val hooks : hooks option ref
val pending_deltas : Wire.t list ref
val pending_unknown_delta : bool ref
val pending_apply_template : bool ref
val reload_pending : bool ref
val reload_first_ms : float ref
val reload_last_ms : float ref
