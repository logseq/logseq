module W = Wire
val repo : unit -> string
module Journal_refs :
  sig
    type entry = Block_count of int | Empty_catalog_and_no_refs
    val current : (string * int * (string, entry) Hashtbl.t) option ref
    val prime_page : string -> Model.block list -> unit Js.Promise.t
    val table : string -> (string, entry) Hashtbl.t option
    val find : ('a, 'b) Hashtbl.t option -> 'a -> 'b option
    val remember : ('a, entry) Hashtbl.t option -> 'a -> entry -> unit
  end
val catch_quiet :
  ?on_error:(unit -> unit) ->
  ?on_failure:(Js.Promise.error -> unit) -> unit Js.Promise.t -> unit Js.Promise.t
val catch_write :
  ?current:(unit -> bool) ->
  ?on_error:(unit -> unit) -> unit Js.Promise.t -> unit Js.Promise.t
val snapshots :
  ?on_error:(unit -> unit) ->
  ?on_failure:(Js.Promise.error -> unit) ->
  ?f:(Wire.t -> unit) -> ?repo:string -> W.t list -> unit
val snapshot_value :
  Views_wire.W.t -> Views_wire.W.t -> Views_wire.W.t option
val key_view_data : string -> W.t -> W.t
val key_views : W.t -> string -> W.t
val key_query : W.t -> W.t
val key_page_identity : string -> W.t
val key_ref_count : string -> W.t
val key_ref_pages_count : string -> W.t
val res : W.t -> W.t
val resource_view_data : string -> W.t -> W.t
val resource_views : W.t -> string -> W.t
val resource_query : W.t -> W.t
val resource_ref_count : string -> W.t
val pull_many :
  ?on_error:(unit -> unit) ->
  ?on_failure:(Js.Promise.error -> unit) ->
  string -> string list -> (W.t list -> unit) -> unit
val get_view_filter_data : ?opts:W.t -> W.t -> (Wire.t -> unit) -> unit
val get_class_properties :
  ?on_error:(unit -> unit) -> W.t -> (W.t list -> unit) -> unit
val get_all_classes : (W.t list -> unit) -> unit
val get_all_properties :
  ?on_error:(unit -> unit) ->
  ?remove_non_queryable:bool -> ?idents:string list -> (W.t list -> unit) -> unit
val get_closed_values : string -> (W.t list -> unit) -> unit
val get_property_values : string -> (Wire.t -> unit) -> unit
val get_all_page_titles : (string list -> unit) -> unit
type children_policy = No_children | Visible_children | Complete_tree
val get_blocks :
  string list ->
  ?metadata:bool ->
  ?children_for:(string -> children_policy) ->
  ?include_property_block:bool ->
  ?breadcrumb_for:(string -> bool) ->
  ?on_error:(unit -> unit) -> (W.t list -> unit) -> unit
val pull_node_labels :
  on_error:(unit -> unit) ->
  (String.t * String.t) list ->
  ((String.t, string) Hashtbl.t -> unit) -> unit
val q : string -> (Wire.t -> unit) -> unit
val apply_ops :
  ?current:(unit -> bool) -> Wire.t list -> (unit -> unit) -> unit
val set_view_property :
  ?current:(unit -> bool) ->
  string -> string -> W.t -> (unit -> unit) -> unit
val remove_view_property :
  ?current:(unit -> bool) -> string -> string -> (unit -> unit) -> unit
val set_gallery_display_properties :
  current:(unit -> bool) -> string -> string list -> (unit -> unit) -> unit
val set_gallery_asset_property :
  current:(unit -> bool) -> string -> string -> (unit -> unit) -> unit
val set_gallery_card_size : string -> string -> (unit -> unit) -> unit
val set_gallery_dimensions : string -> int -> int -> (unit -> unit) -> unit
val save_block_title : String.t -> string -> (unit -> unit) -> unit
val delete_blocks : string list -> (unit -> unit) -> unit
val delete_page : string -> (unit -> unit) -> unit
val includes_prop : string
val excludes_prop : string
val pull_ref_filters :
  ?on_error:(unit -> unit) ->
  string -> ((int * string) list * (int * string) list -> unit) -> unit
val save_ref_filter :
  ?current:(unit -> bool) ->
  string -> prop:string -> ref_eid:int -> add:bool -> (unit -> unit) -> unit
val insert_view_block :
  current:(unit -> bool) ->
  ?on_error:(unit -> unit) ->
  ?after:(unit -> unit) ->
  title:string ->
  uuid:string ->
  page_uuid:string ->
  owner_uuid:string -> feature_type:string -> unit -> unit
val insert_object_block :
  on_error:(unit -> unit) ->
  uuid:string ->
  page_uuid:string ->
  title:string ->
  tags:string list -> props:(W.t * W.t) list -> (Wire.t -> unit) -> unit
val hash_string : string -> int
val clamp_sub : string -> int -> string
val clamp_sub_n : string -> int -> int -> string
val fill0 : string -> int -> string
val gen_view_uuid : owner:string -> feature_type:string -> string
