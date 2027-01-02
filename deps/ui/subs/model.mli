include module type of struct include Document_types end

val journal_entity : block -> bool
val editable_for_block : bool -> block -> bool
val private_tag_ident : string -> bool
val navigation_title : page -> string
val page_node_icon : page -> Node_icon.t option
val page_outliner_blocks : page -> block list -> block list
val sidebar_enabled : t -> bool
val sidebar_visible : t -> bool
val flashcards_enabled : t -> bool
val initial : t
val heading_level : block -> int option
val empty_block : uuid:string -> title:string -> is_page:bool -> block
val block_has_uuid : String.t -> block -> bool
val block_followed_by : page -> before:String.t -> String.t -> block option
type order_marker_style = Decimal | Alphabetic | Roman
val child_order_marker :
  'a option * string option -> 'a option -> int -> string option
val renumber_siblings : ?parent:block -> block list -> block list
val split_insert_blocks :
  ?above:bool ->
  ?inherit_order_list:bool ->
  block list ->
  uuid:String.t ->
  before:string -> new_block:block -> sibling:bool -> block list option
val split_insert :
  ?above:bool ->
  ?inherit_order_list:bool ->
  page ->
  uuid:String.t ->
  before:string -> new_block:block -> sibling:bool -> page option
val delete_in_blocks :
  ?before:String.t -> block list -> String.t -> block list option
val delete_block : ?before:String.t -> page -> String.t -> page option
val indent_in_blocks : block list -> string list -> block list option
val indent_blocks : page -> string list -> page option
val outdent_in_blocks :
  logical:bool -> block list -> string list -> block list option
val outdent_blocks : logical:bool -> page -> string list -> page option
val delete_selected_in_blocks : block list -> string list -> block list option
val reorder_in_blocks :
  block list -> string list ->
  [ `Up | `Down | `Before of string | `After of string ] -> block list option
val move_selected_top_blocks : page -> string list -> bool -> page
val merge_blocks : block list -> block list -> block list
