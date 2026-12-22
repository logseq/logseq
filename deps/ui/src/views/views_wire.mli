module W = Wire
val as_float : W.t -> float option
val ref_uuid : W.t -> string option
val ref_title : W.t -> string option
val ref_id : W.t -> int option
val ref_count_batches : 'a list -> 'a list list
val key_ref_counts : string list -> W.t
val snapshot_slot_value : W.t -> W.t -> W.t option
val snapshot_slot_watch : W.t -> W.t -> W.t list * bool
type view_ent = {
  vu : string;
  vid : int;
  vtitle : string;
  vtype : string;
  vfeature : string;
  vsorting : W.t option;
  vfilters : W.t option;
  vhidden : string list;
  vhidden_explicit : bool;
  vordered : string list;
  vpinned : string list;
  vsized : (string * int) list;
  vgroup_by : string option;
  vgroup_sort_by : string option;
  vgroup_desc : bool option;
  vgallery_display : string list;
  vgallery_asset : string option;
  vgallery_size : string option;
  vgallery_width : int option;
  vgallery_height : int option;
}
val ident_of_value : W.t -> string option
val str_list : W.t -> string list
val decode_view_ent : W.t -> view_ent option
val gallery_dimensions : view_ent option -> int * int
val gallery_column_gap : int
val gallery_row_gap : int
val gallery_columns : width:int -> card_width:int -> int
val gallery_image_dimensions :
  width:int ->
  height:int ->
  natural_width:int option -> natural_height:int option -> int * int
val asset_file_label : title:string -> uuid:string -> ext:string -> string
val gallery_asset_ident :
  asset_class:bool ->
  infer:bool -> cover_idents:string list -> view_ent option -> string option
val gallery_display_property : asset_ident:string option -> string -> bool
val gallery_display_idents :
  column_idents:string list ->
  asset_ident:string option -> view_ent option -> string list
type vrow_group = { gv : W.t; grows : string list; }
type vrow_group_list = { glv : W.t; glparts : (string * string list) list; }
type view_data =
    VFlat of { rows : string list; count : int;
      previews : (string, W.t) Hashtbl.t; qprops : string list;
    }
  | VGrouped of vrow_group list
  | VGroupedList of vrow_group_list list
  | VEmpty
val group_value_uuid : W.t -> string option
val ref_window : int
val max_row_window : int
val join_flat_windows : view_data -> view_data list -> view_data
val has_rows : view_data -> bool
val row_count : view_data -> int
val row_count_distinct : view_data -> int
val slice_view_data : view_data -> int -> view_data
type row_window = {
  rows : string list;
  headers : string list;
  breadcrumbs : string list;
}
val row_window : view_data -> start:int -> stop:int -> row_window
val query_property_idents : W.t -> string list option
val decode_view_data : W.t -> view_data
val decode_ref_counts : W.t -> (string * int) list
val decode_ref_counts_resource : W.t -> ((int * string) * int) list
val prop_text : W.t -> string
