type section = {
  section_key : string;
  repository : string option;
  scope : string;
  page : Model.page;
  is_last : bool;
}
val zoom_root : Model.page -> string option
type ancestor = { ancestor_block : Model.block; ancestor_scope : string; }
type block_row = {
  block : Model.block;
  scope : string;
  row_key : string;
  header_key : string;
  page_uuid : string option;
  depth : int;
  ancestors : ancestor list;
}
type row = Header of section | Block of block_row | Footer of section
val estimated_block_height : float
val estimated_heading_height : float
val estimated_row_height : row -> Float.t
val initial_viewport_stop : float -> float
type projection_source = {
  source_scope : string;
  source_blocks : Model.block list;
}
module Key_map :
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
type body_chunk = { id : int; entries : row array; }
type indexed_row = { row : row; chunk : int option; }
type projected_section = {
  section : section;
  heading : row;
  heading_key : string;
  footer_key : string;
  body : body_chunk list;
  footer : row;
}
type t = {
  sections : projected_section list;
  all_rows : row list Lazy.t;
  row_count : int;
  base_index : (string, indexed_row) Hashtbl.t;
  index_changes : indexed_row option Key_map.t;
  embedded_sources : projection_source list;
}
val rows : t -> row list
val indexed_row : t -> Key_map.key -> indexed_row option
val row_for_key : t -> Key_map.key -> row option
val contains : t -> Key_map.key -> bool
val scoped_key : string -> string -> string
val block_identity : Model.block -> string
val key : row -> string
val same_row : row -> row -> bool
val embedded_scope : scope:string -> Model.block -> string
val displayed_block : scope:string -> Model.block -> string * Model.block
val find_path :
  children_of:(Model.block -> Model.block list) ->
  scope:string -> uuid:string -> section list -> ancestor list option
val same_section : section -> section -> bool
val create :
  ?previous:t ->
  ?reuse_roots:bool ->
  expanded:(scope:string -> Model.block -> bool) ->
  children_of:(Model.block -> Model.block list) -> section list -> t
val block_prefix :
  scope:string ->
  collapsed:(Model.block -> bool) ->
  height:float -> Model.block list -> Model.block list * float
val initial_page_window :
  ?collapsed:Editor_state.String_set.t ->
  height:float -> Model.page -> Model.block list * bool
val journal_min_height : float
val initial_journal_window :
  height:float -> Model.page list -> Model.block list * Model.page list
val find_block :
  t -> scope:string -> uuid:String.t -> (int * block_row) option
val key_for_uuid : t -> scope:string -> uuid:String.t -> string option
val first_block_for_uuid : t -> string -> block_row option
