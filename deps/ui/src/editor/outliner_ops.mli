module S = Editor_state
val context_current : Model.t -> bool
type refresh_owner = {
  entry : Runtime.reload_origin;
  mutable cursor : Runtime.reload_origin option;
  mutable published : bool;
  mutable outcome : Runtime.reload_result option;
}
val refresh_owner : Runtime.reload_origin -> refresh_owner
val refresh_owner_for : refresh_owner option -> refresh_owner option
val refresh_current : ?owner:refresh_owner -> Model.t -> bool
val send_refresh : ?owner:refresh_owner -> Action.t -> unit
exception Owned_refresh_failed of Runtime.reload_result
val require_refresh_success : refresh_owner -> unit Js.Promise.t
val kw : string -> 'a -> Wire.t * 'a
val str : string -> 'a -> Wire.t * 'a
val page_name_sanity_lc : string -> string
val page_fields : string -> (Wire.t * Wire.t) list
val block_map : ?title:string -> ?page:bool -> ?link:int -> string -> Wire.t
val op : string -> Wire.t list -> Wire.t
val uuids_list : string list -> Wire.t
val op_opts : string -> Wire.t
val markdown_heading_level : string -> int option
val strip_markdown_heading : string -> int -> string
val is_source_block : Model.block -> bool
val trim_title : String.t -> string -> string
val caret_after_title_trim : String.t -> string -> int -> int
val pending_autosave_revision : string -> int option
val invalidate_autosave : string -> unit
val saves_in_flight : string -> bool
val after_saves : string -> (unit -> unit) -> unit
val await_saves : string -> unit Js.Promise.t
val lookup_page_reference : origin_repo:string -> string -> string -> Wire.t Js.Promise.t
val block_map_parsed_source :
  ?page:bool ->
  origin_repo:string ->
  source:bool -> string -> string -> Wire.t Js.Promise.t
val block_map_parsed :
  ?page:bool -> String.t -> string -> Wire.t Js.Promise.t
val save_block_parsed :
  ?retract_attributes:bool -> String.t -> string -> Wire.t Js.Promise.t
val save_query_source :
  advanced:bool -> string -> string -> Wire.t Js.Promise.t
val normalized_title : String.t -> string -> string
val insert_blocks :
  ?bottom:bool ->
  ?replace_empty_target:bool ->
  Wire.t list -> string -> sibling:bool -> Wire.t
val delete_blocks : ?discard_empty_library_page:bool -> string list -> Wire.t
val paste_blocks :
  Wire.t list ->
  string -> cut:bool -> sibling:bool -> replace_empty:bool -> Wire.t
val move_blocks : string list -> string -> sibling:bool -> Wire.t
val move_blocks_before : string list -> string -> Wire.t
val move_blocks_bottom : string list -> string -> Wire.t
val move_blocks_top : ?property:string -> string list -> string -> Wire.t
val move_up_down : string list -> bool -> Wire.t
val indent_outdent :
  ?parent_original:string -> logical:bool -> string list -> bool -> Wire.t
val collapse_expand : (string * bool) list -> Wire.t
val create_page : string -> Wire.t
val create_class : string -> Wire.t
val set_block_property : string -> string -> Wire.t -> Wire.t
val pdf_highlight_color_ops :
  uuid:string -> color:string -> color_id:int -> Wire.t -> Wire.t list option
val batch_set_property :
  string list -> string -> Wire.t -> entity_id:bool -> Wire.t
val remove_block_property : string -> string -> Wire.t
val apply_template : string -> string -> Wire.t
val collect_collapsed : S.String_set.t -> Wire.t -> S.String_set.t
val set_collapsed : ?current:(unit -> bool) -> S.String_set.t -> unit
val merge_collapsed :
  ?current:(unit -> bool) -> S.String_set.t -> S.String_set.t -> unit
exception Worker_load_error of Wire.t
val check_loader_result : Wire.t -> unit
val block_ref_counts :
  ?current:(unit -> bool) -> string -> string list -> (string, int) Hashtbl.t Js.Promise.t
val tree_ref_counts :
  ?current:(unit -> bool) -> string -> Model.block list -> (String.t, int) Hashtbl.t Js.Promise.t
val resolve_embed_ref_counts :
  string -> Model.block list -> Model.block list Js.Promise.t
val fill_embed_children :
  ?current:(unit -> bool) ->
  string ->
  int list ->
  S.String_set.t ref -> Model.block list -> Model.block list Js.Promise.t
val ancestors_of : Model.page -> int list
val internal_tag_ident : string -> bool
val collect_tag_ids : int list -> Model.block -> int list
val resolve_block_tags_for :
  ?load_titles:(string ->
                int list ->
                (int * (string * string * bool * string * Model.icon option))
                list Js.Promise.t) ->
  string option -> Model.block list -> Model.block list Js.Promise.t
val resolve_block_tags : Model.block list -> Model.block list Js.Promise.t
val resolve_page_tags : ?refresh_title:bool -> string -> Model.page -> Model.page Js.Promise.t
val fetch_zoom_blocks : string -> string -> Wire.t Js.Promise.t
val prefetch_anchor_refs : string -> Model.block list -> unit Js.Promise.t
val blocks_of_tree_wire :
  string -> Model.page -> Wire.t -> Model.block list Js.Promise.t
val prime_queries_hook : (?visible_rows:int -> string list -> unit Js.Promise.t) ref
val prefetch_ref_tokens :
  current:(unit -> bool) -> string -> string list -> unit Js.Promise.t
val prefetch_title_refs :
  current:(unit -> bool) -> string -> string list -> unit Js.Promise.t
val prefetch_anchor_refs_for :
  current:(unit -> bool) -> string -> Model.block list -> unit Js.Promise.t
val fetch_page_tree_for :
  current:(unit -> bool) ->
  prefetch_refs:bool ->
  ?publish_collapsed:(current:(unit -> bool) -> S.String_set.t -> unit) ->
  string -> Model.page -> Model.block list Js.Promise.t
val prime_query_rows :
  current:(unit -> bool) ->
  ?collapsed:S.String_set.t ->
  ?visible_query_rows:int -> Model.block list -> unit Js.Promise.t
val prime_rows :
  current:(unit -> bool) ->
  ?collapsed:S.String_set.t ->
  ?task:String.t ->
  ?visible_query_rows:int ->
  ?prime_queries:bool -> Model.block list -> unit Js.Promise.t
(** [visible_query_rows] limits how many rows of a flat query table priming
    waits for. The remaining rows load in the background. *)
val fetch_page_blocks_for :
  current:(unit -> bool) ->
  ?initial_viewport:bool ->
  ?prime_queries:bool ->
  ?publish_collapsed:(current:(unit -> bool) -> S.String_set.t -> unit) ->
  string -> Model.page -> Model.block list Js.Promise.t
val fetch_page_blocks :
  string -> Model.page -> Model.block list Js.Promise.t
val fetch_page_parents : string -> string -> Model.block list Js.Promise.t
val fetch_unlinked_exists : stale:(unit -> bool) -> Model.page -> unit
val publish_pane_blocks_hook : (base:Model.page -> Model.page -> unit) ref
val refresh_page_then :
  ?owner:refresh_owner -> (unit -> unit Js.Promise.t) -> unit Js.Promise.t
val refresh_page : unit -> unit Js.Promise.t
val save_timer : int ref
type queued_save = {
  context : Model.t;
  origin : Runtime.reload_origin option;
  uuid : string;
  title : string;
  source : bool;
  opts : Wire.t;
  revision : int;
  quick_add_revision : int;
  editor : S.editing option;
}
val pending_save : queued_save option ref
val pending_save_ready : (unit -> unit) option ref
val autocomplete_owns_save_block : (string -> bool) ref
val set_autocomplete_save_block_owner : (string -> bool) -> unit
val history_opts :
  ?opts:Wire.t -> before:Wire.t -> after:Wire.t -> unit -> Wire.t
val current_history_opts : Wire.t -> Wire.t
val submit_result :
  ?invoke3:(string -> Wire.t -> Wire.t -> Wire.t -> Wire.t Js.Promise.t) ->
  ?current:(unit -> bool) ->
  ?capture_history:bool ->
  Model.t -> Wire.t -> Wire.t list -> Wire.t option Js.Promise.t
val take_pending_save : unit -> queued_save option
val pending_save_for : string -> queued_save option
val take_pending_save_for : string -> queued_save option
val accept_save : ?opts:Wire.t -> String.t -> string -> queued_save
val release_save : queued_save -> unit
val save_pending_result :
  ?current:(unit -> bool) ->
  ?resolved_ref:(string * string) ->
  ?refresh_quick_add:bool -> queued_save -> Wire.t option Js.Promise.t
val save_pending :
  ?current:(unit -> bool) ->
  ?refresh_quick_add:bool -> queued_save -> unit Js.Promise.t
val cancel_pending_save : unit -> unit
val apply_result_for :
  ?current:(unit -> bool) ->
  Model.t ->
  ?flush_save:bool ->
  ?opts:Wire.t -> Wire.t list -> Wire.t option Js.Promise.t
val apply_result :
  ?current:(unit -> bool) ->
  ?flush_save:bool ->
  ?opts:Wire.t -> Wire.t list -> Wire.t option Js.Promise.t
val apply_maintenance : ?options:Wire.t -> Wire.t list -> unit Js.Promise.t
val apply : ?opts:Wire.t -> Wire.t list -> unit Js.Promise.t
val apply_create_page : string -> unit Js.Promise.t
val ensure_journal : string -> unit
val apply_parsed :
  ?opts:Wire.t ->
  rest:Wire.t list -> (String.t * string) list -> unit Js.Promise.t
val delta_helpers : Model.page -> Page_delta.helpers
val splice_journals : ?strict:bool -> Wire.t list -> bool Js.Promise.t
val refresh_route_via_delta :
  ?owner:refresh_owner -> Wire.t option -> unit Js.Promise.t
val refresh_via_delta :
  ?owner:refresh_owner -> Wire.t option -> unit Js.Promise.t
val save_committed :
  ?after:(unit -> unit) -> queued_save -> unit Js.Promise.t
val apply_and_refresh : ?opts:Wire.t -> Wire.t list -> unit Js.Promise.t
val apply_and_refresh_deferred :
  ?opts:Wire.t -> Wire.t list -> unit Js.Promise.t
val last_inserted_uuid : Wire.t option -> string option
val schedule_save : String.t -> string -> unit
val resume_pending_save : unit -> unit
val tag_ends_at : string -> int -> bool
val title_for_edit : string -> string Js.Promise.t
val title_on_entry : String.t -> string -> string Js.Promise.t
val apply_parsed_and_refresh :
  ?opts:Wire.t ->
  ?retract_attributes:bool ->
  rest:Wire.t list -> (String.t * string) list -> unit Js.Promise.t
val apply_block_prefix : string -> [ `Math | `Quote | `Undo_quote | `Number ] -> string -> unit Js.Promise.t
val apply_and_refresh_result :
  ?opts:Wire.t -> Wire.t list -> Wire.t option Js.Promise.t
val fetch_block_by_uuid : string -> string -> Model.block option Js.Promise.t
val resync_open_editor : ?force:bool -> unit -> unit Js.Promise.t
val flush_pending_save : unit -> unit Js.Promise.t
val flush_pending_save_for_unload : unit -> unit Js.Promise.t
val history_cursor : Wire.t -> Wire.t option
val undo : ?owner:refresh_owner -> unit -> unit Js.Promise.t
val redo : ?owner:refresh_owner -> unit -> unit Js.Promise.t
