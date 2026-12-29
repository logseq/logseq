module Hosts : Map.S with type key = string
module String_set :
  sig
    type elt = String.t
    type t = Set.Make(String).t
    val empty : t
    val add : elt -> t -> t
    val singleton : elt -> t
    val remove : elt -> t -> t
    val union : t -> t -> t
    val inter : t -> t -> t
    val disjoint : t -> t -> bool
    val diff : t -> t -> t
    val cardinal : t -> int
    val elements : t -> elt list
    val min_elt : t -> elt
    val min_elt_opt : t -> elt option
    val max_elt : t -> elt
    val max_elt_opt : t -> elt option
    val choose : t -> elt
    val choose_opt : t -> elt option
    val find : elt -> t -> elt
    val find_opt : elt -> t -> elt option
    val find_first : (elt -> bool) -> t -> elt
    val find_first_opt : (elt -> bool) -> t -> elt option
    val find_last : (elt -> bool) -> t -> elt
    val find_last_opt : (elt -> bool) -> t -> elt option
    val iter : (elt -> unit) -> t -> unit
    val fold : (elt -> 'acc -> 'acc) -> t -> 'acc -> 'acc
    val map : (elt -> elt) -> t -> t
    val filter : (elt -> bool) -> t -> t
    val filter_map : (elt -> elt option) -> t -> t
    val partition : (elt -> bool) -> t -> t * t
    val split : elt -> t -> t * bool * t
    val is_empty : t -> bool
    val is_singleton : t -> bool
    val mem : elt -> t -> bool
    val equal : t -> t -> bool
    val compare : t -> t -> int
    val subset : t -> t -> bool
    val for_all : (elt -> bool) -> t -> bool
    val exists : (elt -> bool) -> t -> bool
    val to_list : t -> elt list
    val of_list : elt list -> t
    val to_seq_from : elt -> t -> elt Seq.t
    val to_seq : t -> elt Seq.t
    val to_rev_seq : t -> elt Seq.t
    val add_seq : elt Seq.t -> t -> t
    val of_seq : elt Seq.t -> t
  end
val edit_units : Edit_model.units
type draft_owner =
    < asset_target : string; changed : string -> unit; current : bool;
      dismiss : unit; submit : string -> unit >
type editing_owner = Persisted | Explicit_draft of draft_owner
type drag_owner = { uuid : string; scope : string; }
type drag_preview = {
  source : drag_owner;
  target : (drag_owner * Block_drag.zone) option;
}
val drag_owner : scope:string -> string -> drag_owner
type selection_snapshot = {
  snapshot_selected : String_set.t;
  snapshot_hosts : (string * string) Hosts.t;
  snapshot_scope : string;
  snapshot_footer : string option;
  snapshot_anchor : string option;
  snapshot_anchor_owner : (string * string) option;
  snapshot_action_bar : bool;
}
type draft_selection_return = {
  draft_snapshot : selection_snapshot;
  draft_context : string * Model.route;
}
type editing = {
  uuid : string;
  buffer : string;
  scope : string;
  base : string;
  model : Edit_model.t;
  submit_on_enter : bool;
  reopen : (int -> unit) option;
  owner : editing_owner;
  selection_return : draft_selection_return option;
  epoch : int ref;
}
val mk_editing :
  ?caret:int ->
  ?submit_on_enter:bool ->
  ?reopen:(int -> unit) ->
  ?owner:editing_owner ->
  ?selection_return:draft_selection_return option ->
  uuid:string ->
  buffer:string -> scope:string -> base:string -> unit -> editing
val is_draft : editing -> bool
val replay_current : editing option -> editing option -> bool
val with_model : editing -> Edit_model.t -> editing
type t = {
  editing : editing option;
  selected : String_set.t;
  selected_hosts : (string * string) Hosts.t;
  selection_scope : string;
  selected_footer : string option;
  anchor : string option;
  anchor_owner : (string * string) option;
  action_bar : bool;
  collapsed : String_set.t;
  expanded : String_set.t;
  collapsed_ui : String_set.t;
  expanded_ui : String_set.t;
  inv_tick : int;
  drag : drag_preview option;
}
val initial : t
val st : t Signal.state option ref
val mount : Lui_ui.ui_context -> t -> unit
val get_or_init : Signal.scheduler -> t -> t Signal.state
val ready : unit -> bool
val state : unit -> t Signal.state
val value : unit -> t
val signal : unit -> t Signal.signal
val set : (t -> t) -> unit
val set_with_anchor_owner : (string * string) option -> (t -> t) -> unit
val range_anchor_owner : scope:string -> string -> string * string
type focus_request = {
  focus_uuid : string;
  mutable focus_caret : int;
  focus_armed_ms : float;
  focus_input_seq : int;
  focus_reveal_row : bool;
  mutable focus_click : (float * float * float) option;
  mutable focus_owner : (string * int ref) option;
}
val pending_focus : focus_request option ref
val add_block_entry_in_flight : bool ref
type read_hit =
    Math_hit of Edit_runs.math_hit
  | Text_hit of { offset : int; source : string; }
val click_point :
  (string * float * float * float * read_hit option) option ref
val active_frame : Edit_input.frame Signal.state option ref
val surface_input :
  (Edit_input.frame Signal.state -> string -> Edit_input.event -> unit) ref
val focused_block : string option ref
val get_standalone_buffer : unit -> string option
val get_standalone_uuid : unit -> string option
type focus_replay_result =
  | Focus_replay_consumed
  | Focus_replay_waiting

type focus_action_kind =
  | Focus_action_entry
  | Focus_action_input
  | Focus_action_control
  | Focus_action_racing_key

type focus_action = {
  focus_action_run : unit -> focus_replay_result;
  focus_action_kind : focus_action_kind;
}
val make_focus_action :
  focus_action_kind -> (unit -> focus_replay_result) -> focus_action
val pending_focus_actions : focus_action list ref
val enqueue_focus_action_first : focus_action -> unit
val enqueue_focus_entry_before_racing : focus_action -> unit
type structure_phase = Structure_committing | Structure_finishing
type structure_operation = {
  structure_token : unit ref;
  structure_completion : unit Js.Promise.t;
  mutable structure_phase : structure_phase;
}
val structure_owner : structure_operation option ref
val structure_pending : unit -> bool
val clear_structure_owner : structure_operation -> unit
val optimistic_input_seq : int ref
val optimistic_input_replay : (int * (unit -> unit)) list ref
val pending_edit_actions : (unit -> unit) Queue.t
val pending_edit_real : int ref
val enqueue_edit_action : real:bool -> (unit -> unit) -> unit
val drain_edit_actions : unit -> unit
val last_edit_input_ms : float ref
val last_ui_input_ms : float ref
val edit_input_idle_ms : float
val note_ui_input : unit -> unit
val journal_query_delay_ms : unit -> int
val edit_input_seq : int ref
val note_input : unit -> unit
val merge_plan_seq : int option ref
val clipboard : Ui_services.block_clipboard option ref
val close_block_editor : (unit -> unit) ref
val close_property_editor : (unit -> unit) ref
val commit_route_draft : (unit -> unit Js.Promise.t) ref
val on_window_close :
  scope:Signal.scope -> (unit -> unit Js.Promise.t) -> unit
val on_edit_exit : (scope:string -> string -> unit) -> unit
val notify_edit_exit : scope:string -> string -> unit
val caret_changed : (string -> unit) ref
val edit_markup_changed : (string -> unit) ref
val premeasured_model : Edit_model.t option ref
val scroll_key_into_view : (string -> unit) ref
val before_row_move : (scope:string -> string -> unit) ref
val defer_init : (t -> t) -> unit
val ensure : Lui_ui.ui_context -> unit
type collapse_view = {
  cv_collapsed : String_set.t;
  cv_expanded : String_set.t;
  cv_collapsed_ui : String_set.t;
  cv_expanded_ui : String_set.t;
}
val equal_collapse_view : collapse_view -> collapse_view -> bool
type field_sigs = {
  editing_sig : editing option Signal.signal;
  editing_target_sig : (string * string) option Signal.signal;
  selected_sig : String_set.t Signal.signal;
  selection_sig : (string * String_set.t) Signal.signal;
  history_selection : (string * String_set.t) Signal.state;
  anchor_sig : string option Signal.signal;
  action_bar_sig : bool Signal.signal;
  collapse_sig : collapse_view Signal.signal;
  title_settings_sig : (int * bool) Signal.signal;
  invalidation_sig : int Signal.signal;
  drag_sig : drag_preview option Signal.signal;
}
val field_sigs_opt : field_sigs option ref
val editing_sig : unit -> editing option Signal.signal
val editing_target_sig : unit -> (string * string) option Signal.signal
val selected_sig : unit -> String_set.t Signal.signal
val selection_sig : unit -> (string * String_set.t) Signal.signal
val row_selection_sig : scope:string -> (string * String_set.t) Signal.signal
val history_selected : unit -> String_set.t
val set_history_selected : String_set.t -> unit
val anchor_sig : unit -> string option Signal.signal
val action_bar_sig : unit -> bool Signal.signal
val collapse_sig : unit -> collapse_view Signal.signal
val title_settings_sig : unit -> (int * bool) Signal.signal
val invalidation_sig : unit -> int Signal.signal
val drag_sig : unit -> drag_preview option Signal.signal
val bump_invalidation : unit -> unit
val set_silent : (t -> t) -> unit
val read : unit -> t
val drag : unit -> drag_preview option
val set_drag : drag_preview option -> unit
val editing : unit -> editing option
val editing_uuid : unit -> string option
val note_exited_editing : editing -> unit
val clear_exited_editing : unit -> unit
val exited_editing : unit -> editing option
val selection_state : unit -> t
val selection_snapshot : unit -> selection_snapshot option
val selected : unit -> String_set.t
val selection_scope : unit -> string
val interaction_scope : unit -> string
val is_selected : String_set.elt -> bool
val pane_scope_prefix : string
val is_pane_scope : string -> bool
val focused_pane_scope : (unit -> string option) ref
val row_id : scope:string -> string -> string
val add_selection_row :
  String_set.t * (string * string) Hosts.t -> string * (string * string) ->
  String_set.t * (string * string) Hosts.t
val is_selected_in_view :
  scope:string -> string -> string * String_set.t -> bool
val is_collapsed : String_set.elt -> bool
val is_expanded : String_set.elt -> bool
type block_source_kind = Outliner | Journal_list | Field_editor
type block_source = {
  source_scope : string;
  source_kind : block_source_kind;
  source_blocks : unit -> Model.block list;
  focused_root : string option;
  publish_blocks : (Model.block list -> unit) option;
  source_page_is_library : bool;
  sync_committed_titles : bool;
}
val extra_sources : block_source list ref
val make_block_source :
  scope:string ->
  kind:block_source_kind ->
  ?focused_root:string ->
  ?publish_blocks:(Model.block list -> unit) ->
  ?page_is_library:bool ->
  ?sync_committed_titles:bool -> (unit -> Model.block list) -> block_source
val add_block_source :
  scope:string ->
  kind:block_source_kind ->
  ?focused_root:string ->
  ?publish_blocks:(Model.block list -> unit) ->
  ?page_is_library:bool ->
  ?sync_committed_titles:bool -> (unit -> Model.block list) -> unit
val block_source : string -> block_source option
val selection_owner_scope : string -> string
val collapse_key : string -> string -> string
val collapsed_in : scope:string -> t -> String_set.elt -> bool
val is_collapsed_in : ?scope:string -> String_set.elt -> bool
val collapsed_ui_transform : scope:string -> string -> bool -> t -> t
val expand_occurrence_transform : scope:string -> string -> t -> t
val set_collapsed : ?scope:string -> string -> bool -> unit
val becoming_pane : unit -> bool
val copy_collapse : from:string -> into:string -> unit
val clear_collapse_scope : ?descendants:bool -> scope:string -> unit -> unit
val expand_root : scope:string -> string -> unit
val effective_collapsed_in_view :
  scope:string -> String_set.elt -> bool -> collapse_view -> bool
val effective_collapsed : ?scope:string -> Model.block -> bool
val anchor : unit -> string option
val selection_active : unit -> bool
val editor_start_pos : int option ref
val clear_editor_start_pos : unit -> unit
val note_editor_start_pos_from_arrow : int -> unit
val history_editing : editing -> Wire.t
val history_cursor : ?scope:string -> unit -> Wire.t
val history_input_before : Wire.t option ref
val record_history_start : ?force:bool -> editing -> unit
val consume_history_before_editing : editing -> Wire.t
val consume_history_before : unit -> Wire.t * Wire.t
val restore_history : (Wire.t -> unit Js.Promise.t) ref
val page_blocks : unit -> Model.block list
val children_of : Model.block -> Model.block list
val has_query_body : Model.block -> bool
val can_fold_title : Model.block -> bool
val can_fold_block : Model.block -> bool
val rendered_block : scope:string -> Model.block -> Model.block
val rendered_block_tree : scope:string -> Model.block -> Model.block
val find_in : Model.block list -> String.t -> Model.block option
val remove_block_source : scope:string -> unit
val register_block_source :
  scope:string ->
  kind:block_source_kind ->
  ?focused_root:string ->
  ?publish_blocks:(Model.block list -> unit) ->
  ?page_is_library:bool ->
  ?sync_committed_titles:bool -> (unit -> Model.block list) -> unit -> unit
val is_page_scope : string -> bool
val journals_in_scope : string -> Model.page list option
val builtin_blocks_in_scope : string -> Model.block list option
val shows_journals : unit -> bool
val blocks_in_scope : string -> Model.block list
val outliner_blocks_in_scope : string -> Model.block list option
val project_outline : String.t option -> Model.block list -> Model.block list
val iter_writable_outlines :
  (string option -> Model.block list -> (Model.block list -> unit) -> unit) ->
  unit
val original_owner_in_scope : scope:string -> String.t -> String.t * string
val selected_owner_in_scope : scope:string -> string -> string * string
val embedded_occurrence_scope :
  owner:string -> host:string -> string -> string option
val original_uuid_in_scope : scope:string -> String.t -> String.t
val local_asset_file : string -> Model.block -> string option
val find : String.t -> Model.block option
val is_source_block : Model.block -> bool
val bind_edit_markup : Signal.scope -> 'a Signal.signal -> unit
type occurrence_registry = {
  source : editing option Signal.signal;
  listeners : (string, (unit -> unit) list) Hashtbl.t;
  subscription : Signal.subscription;
}
val set_standalone_editor : (string * string) option -> unit
val preview_tag : repo:string -> uuid:string -> id:int -> title:string -> unit -> unit
val pending_tags_for : string -> (int * string) list
val pending_tags_signal : Lui_ui.ui_context -> string -> (int * string) list Signal.signal
val editing_occurrence :
  Lui_ui.ui_context -> scope:string -> string -> bool Signal.signal
val mirror_occurrence :
  Lui_ui.ui_context -> ?scope:string -> string -> string option Signal.signal
type title_override = {
  displayed : string;
  revision : int option;
  stored : string option;
}
val display_overrides : (string, title_override) Hashtbl.t
val on_committed_title : string -> (string -> unit) -> unit -> unit
val notify_committed_title : string -> string -> unit
val snapshot_mirror :
  Lui_ui.ui_context -> scope:string -> string -> string option Signal.signal
val override_title : ?revision:int -> string -> string -> unit
val retire_title_override : string -> string -> unit
val settle_title_override :
  String.t -> revision:int -> displayed:string -> stored:string -> unit
val unsaved_title_override : string -> string -> bool
val title_too_long : string -> Model.block -> bool
val title_for : string -> string -> string
val title_signal :
  Lui_ui.ui_context -> string option -> string -> string Signal.signal
val clear_overrides : ?through:int -> unit -> unit
val prune_overrides : String.t list -> unit
val code_buffer_of : (string -> string option) ref
val code_focus : (caret:int -> string -> bool) ref
val code_instance_live : (string -> bool) ref
val pending_raw_reenter : string option ref
val set_raw_code : string option -> unit
val is_raw_code : string -> bool
val find_parent_in :
  Model.block list -> String.t -> (Model.block option * int) option
val find_parent_in_scope :
  scope:string -> String.t -> (Model.block option * int) option
val has_siblings_on_both_sides : scope:string -> String.t -> bool
val find_parent : String.t -> (Model.block option * int) option
val static_row_scope : scope:string -> nested:bool -> Model.block -> string
val map_visible : scope:string -> (scope:string -> depth:int -> Model.block -> 'a) -> 'a list
val flat_visible : ?scope:string -> unit -> Model.block list
val flat_all : unit -> Model.block list
val prev_visible : ?scope:string -> String.t -> Model.block option
val next_visible : ?scope:string -> String.t -> Model.block option
val find_siblings_in_scope : scope:string -> string -> (Model.block list * int) option
val prev_sibling : ?scope:string -> String.t -> Model.block option
