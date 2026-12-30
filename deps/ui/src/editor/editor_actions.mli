module S = Editor_state
module Ops = Outliner_ops
val code_document : Model.block -> string * (string -> string)
val code_source : string -> string -> string
val live_buffer : string -> string
val edit_model : string -> Edit_model.t option
val update_model : string -> (Edit_model.t -> Edit_model.t) -> unit
val caret_of : string -> int
val needs_measured_overlay : Edit_model.t -> bool
val refresh_editor_frame :
  ?waiting:bool ->
  ?flush:bool ->
  string -> Edit_model.t -> Edit_input.frame Signal.state -> bool
val sel_span_of : Edit_model.t -> int * int
val sel_span : string -> int * int
val click_offset : string -> 'a * float * float -> int option
val initial_click_pending : string -> bool
val cancel_pending_focus : unit -> unit
val splice_range : string -> int -> int -> string -> unit
val sync_buffer : string -> string -> unit
val drain_gate : bool ref
val note_focus_blur : string -> unit
val drain_pending_focus_actions : unit -> unit
val refresh_overlay :
  ?frame:Edit_input.frame Signal.state ->
  ?model:Edit_model.t -> ?flush:bool -> string -> bool
val set_caret : string -> int -> unit
val focus_pending : unit -> unit
val request_focus : string -> int -> unit
val dismiss_draft : ?notify:bool -> S.editing -> unit
val submit_draft : string -> unit
val draft_contains_target : Ui_services.el option -> bool
type split_commit = {
  persist :
    context:Model.t -> current:(unit -> bool) -> Wire.t option Js.Promise.t;
  save : Ops.queued_save option;
  context : Model.t;
  restore : S.editing;
  replay_after : int;
  reconcile_delay_ms : int;
}
type split_batch = {
  owner : Ops.refresh_owner;
  commits : split_commit Queue.t;
  mutable running : bool;
  mutable input_ready : bool;
  mutable wake_reconcile : (unit -> unit) option;
  mutable committed : int;
  mutable restore : S.editing option;
  mutable replay_after : int;
  mutable last_response : Wire.t option;
}
val active_split_batch : split_batch option ref
val structure_owner : S.structure_operation option ref
val split_input_pending : unit -> bool
val optimistic_split_input_ready : unit -> bool
val enqueue_after_structure : (unit -> unit) -> unit
val retire_split : split_batch -> unit
type structure_guard = {
  structure_current : unit -> bool;
  structure_owned : unit -> bool;
  structure_refresh : unit -> unit Js.Promise.t;
  structure_finish : unit -> unit;
}
val run_structure :
  ?recover:(bool -> S.editing option) ->
  ?current_guard:structure_guard ->
  restore:S.editing option -> unit Js.Promise.t -> (unit -> unit) -> unit
val with_focus_after :
  ?recover:(bool -> S.editing option) ->
  restore:S.editing option -> string -> int -> unit Js.Promise.t -> unit
val model_title : String.t -> string
val display_title : String.t -> string
val buffer_needs_save : String.t -> string -> bool
val commit_result :
  ?after:(unit -> unit) -> String.t -> string -> unit Js.Promise.t
val save_if_dirty : String.t -> unit
val pending_blur_uuid : string option ref
val clear_pending_blur : unit -> unit
val scope_of_el : Ui_services.el -> string
val scope_of_uuid : string -> string
val drain_navigation_input : (unit -> unit) ref
val enter_edit :
  ?scope:string ->
  ?submit_on_enter:bool ->
  ?reopen:(int -> unit) -> String.t -> int -> unit
val focus_or_enter_edit :
  ?submit_on_enter:bool ->
  ?reopen:(int -> unit) -> scope:string -> String.t -> int -> unit
val committed_caret : S.editing -> int
val restore_editing_session : S.editing -> unit
val restore_selection_snapshot : S.selection_snapshot -> unit
val last_edit_uuid : string option ref
val library_context : scope:string -> unit -> bool
val with_escape_edit_exit : (unit -> 'a) -> 'a
val escape_edit_exit_in_progress : unit -> bool
val exit_edit : select:bool -> unit
val exit_editing_session : Editor_state.editing -> (unit -> unit) -> unit
val blur_commit : unit -> unit
val flush_edit : unit -> unit
val after_pending_input :
  ?dismiss_drafts:bool -> ?keep_editor:(unit -> bool) -> (unit -> 'a Js.Promise.t) -> 'a Js.Promise.t
val enter_draft :
  uuid:string -> scope:string -> buffer:string -> owner:S.draft_owner -> unit
val schedule_blur_commit : ?keep:(unit -> bool) -> unit -> unit
val ordered_block : Model.block -> bool
val drop_own_order_list :
  string ->
  Model.block -> string -> (Model.block option * int) option Lazy.t -> bool
val optimistic_structure_edit :
  ?owner:Ops.refresh_owner ->
  ?before_publish:(unit -> unit) ->
  (Model.block list -> Model.block list option) -> unit
val can_split_optimistically : String.t -> bool
val split_at_cursor : String.t -> unit
val insert_sibling_after :
  ?after_insert:(string -> unit Js.Promise.t) ->
  ?force_sibling:bool -> ?source:string -> String.t -> unit
val move_children_ops : Model.block -> string -> Wire.t list
val is_parent_of : Model.block -> string -> bool
val same_parent : String.t -> String.t -> bool
val boundary_merge_allowed : Model.block -> Model.block -> bool
val merge_source : markup:bool -> string -> string -> string * int
val can_backspace_optimistically : String.t -> bool
val move_children_except_ops : Model.block -> string -> string -> Wire.t list
val merge_next : String.t -> unit
val flat_uuids : unit -> string list
val selection_forest : unit -> Model.block list
type selected_snapshot = {
  selection : S.String_set.t;
  scope : string;
  uuids : string list;
  blocks : Model.block list;
  roots : Model.block list;
  unresolved : S.String_set.t;
}
val selected_snapshot : ?for_delete:bool -> unit -> selected_snapshot
val selected_uuids : unit -> string list
val open_selected_block : at_end:bool -> unit -> unit
val index_of : 'a list -> 'a -> int
val anchor_is_page_title : string -> bool
val selection_range : ?head_scope:string -> ?head_owner:(string * string) -> string -> string -> (string * (string * string)) list
val range_between : string -> string -> string list
val extend_selection : bool -> unit
val select_single_in : scope:string -> S.String_set.elt -> unit
val select_single : S.String_set.elt -> unit
val select_all : unit -> unit
val clear_selection : ?scope:string -> unit -> unit
val show_action_bar : unit -> unit
val hide_action_bar : unit -> unit
val shift_arrow_select : bool -> unit
val select_parent : unit -> unit
val initial_selection_available : unit -> bool
val move_selection_focus : bool -> unit
val select_footer : scope:string -> string -> unit
val indent_or_outdent : indent:bool -> unit
val move_blocks_up_down : ?uuid:String.t -> bool -> unit
val delete_selection : unit -> unit
val delete_selection_from_block_menu : unit -> unit
type block_drag = {
  source : string;
  scope : string;
  origin : string * Model.route;
  selected : S.String_set.t;
  roots : string list;
}
val is_descendant : String.t -> S.String_set.elt -> bool
val begin_block_drag : scope:string -> S.String_set.elt -> unit
val end_block_drag : unit -> unit
val dragged_block_uuids : String.t -> String.t list
val can_drop_dragged_block : S.String_set.elt -> String.t -> bool
val drop_dragged_block :
  alt:bool -> scope:string -> S.String_set.elt -> String.t -> string -> unit
val has_selected_ancestor : S.String_set.t -> String.t -> bool
type clipboard_payload =
    Clipboard_blocks of bool * Wire.t list
  | Clipboard_embed of string
val encode_block_clipboard : repo:string -> cut:bool -> Wire.t list -> string
val encode_embed_clipboard : repo:string -> string -> string
val decode_block_clipboard :
  repo:string -> string -> clipboard_payload option
val block_clipboard :
  ?include_page_content:bool ->
  repo:string ->
  cut:bool -> string list -> Ui_services.block_clipboard Ui_task.t
val cancel_clipboard_actions : unit -> unit
val copy_embed : String.t -> unit
val cut_editing_text : String.t -> unit Ui_task.t
val cut_block_text : String.t -> unit
val copy_selection_text : ?plain:bool -> unit -> unit
val cut_selection_text : unit -> unit
val cut_selection_from_block_menu : unit -> unit
val copy_selection : Ui_services.ev -> unit
val cut_selection : Ui_services.ev -> unit
val is_url : string -> bool
val outline_serialization_text : string -> string option
val paste_source_text : text:string -> html:string -> string
val paste_editor_text : Edit_model.t -> text:string -> html:string -> string
val paste_session_current : unit -> unit -> bool
val insert_embed : target_id:int -> unit
val paste_clipboard_text : String.t -> unit Ui_task.t
val paste_clipboard_structured : string -> unit Ui_task.t
val paste_focus : ?scope:string -> unit -> Wire.t option -> unit
val paste_copied_blocks :
  ?scope:string -> bool * Wire.t list ->
  string -> sibling:bool -> replace_empty:bool -> Wire.t option Js.Promise.t
val splice_clipboard_text : String.t -> string -> unit
val paste_into_editor :
  clipboard:clipboard_payload option -> Ui_services.ev -> unit
val paste_from_clipboard :
  cached:Ui_services.block_clipboard option -> Ui_services.ev -> unit
val toggle_collapse_block :
  scope:string -> persist:bool -> Model.block -> unit
val toggle_open_block_children :
  flat:bool -> scope:string -> persist:bool -> Model.block -> unit
val toggle_collapse : ?scope:string -> String.t -> unit
val set_collapsed : ?scope:string -> String.t -> bool -> unit
val collapse_expand : collapse:bool -> unit -> unit
val toggle_children_collapse : unit -> unit
val toggle_open_blocks : unit -> unit
module History_ui :
  sig
    val map : (string * Wire.t) list -> Wire.t
    val route_for_snapshot : (unit -> Model.route) ref
    val snapshot : Model.route -> Wire.t
    val current_snapshot : unit -> Wire.t
    val href : Wire.t -> string option
    val restoring : string option ref
    val record_states : Wire.t -> Wire.t -> unit
    val record_navigation : before:Model.route -> after:Model.route -> unit
    val restore : Wire.t -> bool
  end
val restore_history : Wire.t -> unit Js.Promise.t
val undo : unit -> unit
val redo : unit -> unit
val route_of : String.t -> Edit_input.route
val conduit_of : string -> Edit_input.conduit
val measured_partitions : string -> (int * int) list -> bool
val measure_lines :
  Edit_model.t -> Edit_input.conduit -> (int * int) list option
val refresh_lines : Edit_model.t -> Edit_input.conduit -> Edit_model.t
val page_title_focusable : unit -> bool
type arrow_nav_target = Arrow_nav_block of string | Arrow_nav_title of string
val title_target : horizontal:bool -> Property_navigation.owner -> Property_navigation.stop option
val move_from_title : horizontal:bool -> Property_navigation.owner -> Edit_model.t -> arrow_nav_target option
val move_boundary :
  horizontal:bool ->
  up:bool ->
  caret:int ->
  [< `Block of string * String.t
   | `Control of Property_navigation.owner * string ] ->
  arrow_nav_target option
val arrow_nav : ?model:Edit_model.t -> String.t -> bool -> arrow_nav_target option
val arrow_edge : String.t -> bool -> unit
val append_block :
  ?for_page:string -> ?scope:string -> ?library:bool -> unit -> unit
val quick_add_open_dialog : string -> Model.block list -> unit
val load_quick_add : string -> bool Js.Promise.t
val open_quick_add : unit -> unit
val quick_add_busy : bool ref
val quick_add_blocks_to_today : unit -> unit
val quick_add : unit -> unit
val zoom_to : string -> unit
val edit_after_navigation : ?scope:string -> ?caret:int -> string -> unit
val has_pending_zoom : unit -> bool
val consume_pending_zoom : unit -> (string * int * string option) option
val zoom_out : unit -> unit
val trigger_asset_upload : unit -> unit
type asset_upload = {
  upload_repo : string;
  upload_route : Model.route;
  upload_target : string;
  upload_edit : S.editing option;
  upload_sibling : bool;
  upload_empty : bool;
  upload_confirmed : bool;
  upload_property : ((string list -> unit Js.Promise.t) * (bool -> unit)) option;
}
val active_asset_clauses : string
val track_asset_upload : asset_upload -> unit Js.Promise.t -> unit Js.Promise.t
val find_asset_by_checksum :
  asset_upload -> string -> (string * string * string option) option Js.Promise.t
val retry_asset_upload : asset_upload -> string -> unit
val capture_asset_upload :
  ?drop_target:String.t -> unit -> asset_upload option
val asset_upload_current : asset_upload -> bool
val check_asset_upload : asset_upload -> unit
val commit_uploaded_assets : asset_upload -> Wire.t list -> unit Js.Promise.t
val commit_prepared_asset_upload :
  asset_upload ->
  (asset_upload -> Wire.t list Js.Promise.t) -> unit Js.Promise.t
val file_ext : string -> string
val file_title : string -> string
val asset_block_map :
  uuid:string ->
  title:string -> ext:string -> size:int -> checksum:string -> Wire.t
val create_whiteboard_asset : string -> unit
val upload_file_snapshots : (Ui_services.file list -> unit) ref
val make_focus_request : ?click:(float * float * float) -> ?owner:(string * int ref) -> ?reveal_row:bool -> string -> int -> S.focus_request
