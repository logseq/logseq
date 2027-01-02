module W = Wire
module Sset :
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
module Smap :
  sig
    type key = String.t
    type 'a t = 'a Map.Make(String).t
    val empty : 'a t
    val add : key -> 'a -> 'a t -> 'a t
    val add_to_list : key -> 'a -> 'a list t -> 'a list t
    val update : key -> ('a option -> 'a option) -> 'a t -> 'a t
    val singleton : key -> 'a -> 'a t
    val remove : key -> 'a t -> 'a t
    val merge :
      (key -> 'a option -> 'b option -> 'c option) -> 'a t -> 'b t -> 'c t
    val union : (key -> 'a -> 'a -> 'a option) -> 'a t -> 'a t -> 'a t
    val cardinal : 'a t -> int
    val bindings : 'a t -> (key * 'a) list
    val min_binding : 'a t -> key * 'a
    val min_binding_opt : 'a t -> (key * 'a) option
    val max_binding : 'a t -> key * 'a
    val max_binding_opt : 'a t -> (key * 'a) option
    val choose : 'a t -> key * 'a
    val choose_opt : 'a t -> (key * 'a) option
    val find : key -> 'a t -> 'a
    val find_opt : key -> 'a t -> 'a option
    val find_first : (key -> bool) -> 'a t -> key * 'a
    val find_first_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val find_last : (key -> bool) -> 'a t -> key * 'a
    val find_last_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val iter : (key -> 'a -> unit) -> 'a t -> unit
    val fold : (key -> 'a -> 'acc -> 'acc) -> 'a t -> 'acc -> 'acc
    val map : ('a -> 'b) -> 'a t -> 'b t
    val mapi : (key -> 'a -> 'b) -> 'a t -> 'b t
    val filter : (key -> 'a -> bool) -> 'a t -> 'a t
    val filter_map : (key -> 'a -> 'b option) -> 'a t -> 'b t
    val partition : (key -> 'a -> bool) -> 'a t -> 'a t * 'a t
    val split : key -> 'a t -> 'a t * 'a option * 'a t
    val is_empty : 'a t -> bool
    val is_singleton : 'a t -> bool
    val mem : key -> 'a t -> bool
    val equal : ('a -> 'a -> bool) -> 'a t -> 'a t -> bool
    val compare : ('a -> 'a -> int) -> 'a t -> 'a t -> int
    val for_all : (key -> 'a -> bool) -> 'a t -> bool
    val exists : (key -> 'a -> bool) -> 'a t -> bool
    val to_list : 'a t -> (key * 'a) list
    val of_list : (key * 'a) list -> 'a t
    val to_seq : 'a t -> (key * 'a) Seq.t
    val to_rev_seq : 'a t -> (key * 'a) Seq.t
    val to_seq_from : key -> 'a t -> (key * 'a) Seq.t
    val add_seq : (key * 'a) Seq.t -> 'a t -> 'a t
    val of_seq : (key * 'a) Seq.t -> 'a t
  end
type feature = string
type sort_item = { s_id : string; s_asc : bool; }
val default_sorting : sort_item list
type filter_clause = { c_prop : string; c_op : string; c_val : W.t option; }
type table_resize = {
  resize_owner : int;
  resize_view : string;
  resize_column : string;
  resize_x : float;
  resize_width : int;
  resize_prefix : int Smap.t;
  resize_preview : int;
}
type column = {
  c_id : string;
  c_name : string;
  c_type : string;
  c_prop : W.t option;
  c_disable_hide : bool;
  c_many : bool;
}
val node_property : column -> bool
type inst_kind =
    KAllPages
  | KTagPage of string
  | KPropertyPage of string
  | KQuery of { block_uuid : string; }
  | KLinkedRefs
  | KUnlinkedRefs
type vstate = {
  view_uuid : string;
  views : Views_wire.view_ent list;
  view_ent : Views_wire.view_ent option;
  sorting : sort_item list;
  filters_or : bool;
  filters : filter_clause list;
  filters_open : bool option;
  input : string;
  search_open : bool;
  new_row_title : string option;
  group_by : string option;
  group_sort_by : string option;
  group_desc : bool option;
  display_type : string;
  selected : Sset.t;
  table_select_all : bool;
  table_excluded : Sset.t;
  table_selection_epoch : int;
  table_action_pending : int option;
  table_anchor : string option;
  edited_row : (string * int) option;
  table_cell_focus : (string option * string * string) option;
  table_resize : table_resize option;
  table_flex_widths : int Smap.t;
  hidden : Sset.t;
  hidden_explicit : bool;
  ordered : string list;
  pinned : Sset.t;
  sized : int Smap.t;
  columns : column list;
  data : Views_wire.view_data;
  table_offset : int option;
  view_error : string option;
  blocks : (string, W.t) Hashtbl.t;
  list_models : (string, Model.block) Hashtbl.t;
  loading : bool;
  collapsed_groups : Sset.t;
  query_rows : string list;
  query_error : string option;
  asset_class : bool;
  query_idents : string list;
  is_advanced : bool;
  query_scalar_rows : W.t list;
  query_view : (W.t, string) result option;
  qsrc : string;
  query_builder_revision : int;
  query_block_uuid : string;
  query_page_title : string option;
  query_has_settings : bool;
  query_editor_open : bool;
  props_loaded : bool;
  all_props : (string, W.t) Hashtbl.t;
  node_filter_labels : (string, string) Hashtbl.t;
  ref_titles : (string, string) Hashtbl.t;
  fetch_limit : int;
  items_count : int;
  ref_pages_count : (string * int) list;
  ref_includes : (int * string) list;
  ref_excludes : (int * string) list;
  refs_total : int;
}
type resource_watch = { rw_keys : W.t list; rw_all : bool; }
type query_functions = {
  expressions : (string, int) Hashtbl.t;
  results : W.t Signal.state;
  refreshers : (unit -> unit) list ref;
  refresh_pending : bool ref;
}
type inst = {
  id : int;
  collapse_scope : string;
  virtualize : bool;
  kind : inst_kind;
  query_host_page_title : string option;
  feature : feature;
  owner : W.t;
  st : vstate Signal.state;
  staging_current : (unit -> bool) option;
  data_gen : int ref;
  mounted_repo : string;
  pending_data : int option ref;
  pending_selection : int option ref;
  pending_query_source : string option ref;
  query_functions : query_functions option;
  reconfigure_request : Ui_effect.request;
  data_context_revision : int ref;
  catalog_watch : resource_watch option ref;
  resource_watch : resource_watch option ref;
  watch_entities : (string, unit) Hashtbl.t;
  gallery_display_request : Ui_effect.request;
  gallery_asset_request : Ui_effect.request;
  header_widths : (string, int) Hashtbl.t;
  gallery_width : int Signal.state;
}
val empty_vstate : unit -> vstate
val fresh_collapse_scope : unit -> string
val make_with_state :
  ?staging_current:(unit -> bool) ->
  sched:Signal.scheduler ->
  kind:inst_kind -> feature:feature -> owner:W.t -> vstate -> inst
val make :
  sched:Signal.scheduler ->
  kind:inst_kind -> feature:feature -> owner:W.t -> inst
val new_fetch : inst -> int
val fetch_fresh : inst -> int -> bool
val view_data_revision : int ref
val current_context : unit -> unit -> bool
val clear_catalog_watch : inst -> unit
val set_catalog_watch : inst -> W.t list -> bool -> unit
val clear_resource_watch : inst -> unit
val set_resource_watch : inst -> W.t list -> bool -> unit
val watch_entity : inst -> string -> unit
val catalog_watch_hit : inst -> W.t list -> bool
val data_watch_hit : inst -> W.t list -> bool
val resource_watch_hit : inst -> W.t list -> bool
val get : inst -> vstate
val windowed_objects : inst -> bool
val more_object_rows : inst -> Views_wire.view_data -> bool
val current_view : inst -> unit -> bool
val set : inst -> vstate -> unit
val update : inst -> (vstate -> vstate) -> unit
val table_row_selected : vstate -> Sset.elt -> bool
val table_clear_selection : vstate -> vstate
val table_select_all_rows : vstate -> bool -> vstate
val table_set_rows : vstate -> rows:Sset.elt list -> checked:bool -> vstate
val table_select_row :
  vstate ->
  rows:Sset.elt list -> uuid:Sset.elt -> checked:bool -> shift:bool -> vstate
val start_table_resize :
  vstate -> owner:int -> column:string -> x:float -> width:int -> prefix:int Smap.t -> vstate
val move_table_resize : vstate -> owner:int -> x:float -> vstate
val finish_table_resize : vstate -> owner:int -> commit:bool -> vstate
val table_fit_current : started:vstate -> vstate -> bool
val sorting_to_wire : sort_item list -> W.t
val sorting_of_wire : W.t -> sort_item list
val filters_of_wire : W.t -> filter_clause list * bool
val filters_to_wire : filter_clause list -> bool -> W.t
val effective_group_by : vstate -> string option
val pin_edited_row : vstate -> string -> vstate
val reconcile_table_order :
  vstate ->
  ?table_offset:int option ->
  Views_wire.view_data -> Views_wire.view_data * (string * int) option
val query_row_options : inst -> vstate -> (W.t * W.t) list
val ctx_of : ?state:vstate -> inst -> W.t
val apply_view_entity : vstate -> Views_wire.view_ent -> vstate
val display_title : Views_wire.view_ent -> string
val effective_hidden : vstate -> Sset.t
val write_sorting :
  ?current:(unit -> bool) -> vstate -> (unit -> unit) -> unit
val persist_sorting : inst -> unit
val filters_collapsible : inst -> bool
val filters_shown : inst -> vstate -> bool
val persist_filters : inst -> unit
val owner_uuid : inst -> string option
val persist_group_by :
  current:(unit -> bool) ->
  view_uuid:string -> string option -> (unit -> unit) -> unit
val persist_hidden : inst -> unit
val write_ordered :
  ?current:(unit -> bool) -> vstate -> (unit -> unit) -> unit
val persist_sized : inst -> unit
val configure_display_type : inst -> string -> vstate -> vstate
val persist_display_type :
  current:(unit -> bool) ->
  previous:vstate -> vstate -> (unit -> unit) -> unit
val persist_group_desc : inst -> bool -> unit
val persist_group_sort_by_ident :
  inst -> string option -> (unit -> unit) -> unit
type view_placement = Before of string | After of string
val move_view :
  Views_wire.view_ent list ->
  uuid:string ->
  to_index:int -> (Views_wire.view_ent list * view_placement) option
type ops = {
  o_refresh : inst -> unit;
  o_select_view : inst -> Views_wire.view_ent -> unit;
  o_reconfigure :
    inst ->
    (vstate -> vstate) ->
    (current:(unit -> bool) ->
     previous:vstate -> vstate -> (unit -> unit) -> unit) ->
    unit;
  o_refresh_src : inst -> string -> unit;
  o_create_view : inst -> on_created:(Views_wire.view_ent -> unit) -> unit;
  o_move_view : inst -> string -> int -> unit;
  o_rename_box : inst -> Views_wire.view_ent -> Lui_elements.t * (unit -> bool);
  o_export : inst -> unit;
  o_add_object : ?title:string -> inst -> unit;
  o_title_of_uuid : inst -> string -> string;
  o_load_more : inst -> unit;
  o_full_action_rows :
    ?current:(unit -> bool) -> inst -> ((Views_wire.view_data, string) result -> unit) -> unit;
}
val ops_ref : ops option ref
val ops : unit -> ops
val search_input_id : inst -> string
val change_result_scope : inst -> vstate -> vstate
val clear_search : inst -> close:bool -> unit
val set_filters : inst -> filter_clause list -> bool -> unit
val install_ops : ops -> unit
