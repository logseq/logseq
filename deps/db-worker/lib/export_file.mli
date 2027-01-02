(** Structured page/block export trees and Markdown serialization. *)

type context =
  { export_bullet_indentation : string
  ; excluded_properties : Datascript.attr list
  ; export_properties_as_list_items : bool
  ; export_node_property_values_as_page_refs : bool
  ; export_default_property_values_as_blocks : bool
  ; preserve_block_refs : bool
  ; asset_base_url : string option
  ; date_formatter : string option
  ; encode_highlight_as_mark : bool
  }

val mirror_context : context

type tree_opts =
  { init_level : int option
  ; link : bool
  ; include_page_properties : bool
  ; open_blocks_only : bool
  ; heading_to_list : bool
  ; include_properties : bool
  ; include_fenced_tags : bool
  ; max_level : int option
    (** Markdown "Max depth": outline blocks below this level are left
        out. Long-form paragraphs always stay. *)
  }

val default_tree_opts : tree_opts

type export_node =
  { export_content : string
  ; export_children : export_node list
  }

val sort_properties : Datascript.entity list -> Datascript.entity list

(** Resolve the displayed entity and ordered children for this occurrence.
    The mirror uses the same traversal to align tags and status with each line. *)
val export_occurrence :
  Datascript.entity -> tree_opts -> Db_reference.IdSet.t ->
  Datascript.entity * tree_opts * Datascript.entity list * Db_reference.IdSet.t

val block_to_content :
  Datascript.db ->
  block_uuid:string -> opts:tree_opts -> ctx:context -> string

val structured_tree :
  Datascript.db ->
  block_uuid:string -> opts:tree_opts -> ctx:context -> export_node list

val get_all_page_content :
  Datascript.db -> ctx:context -> (string option * string * int option) list
