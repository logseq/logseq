module D = Properties_data
module S = Properties_state
module Sel = Properties_select
module W = Wire
val panel_column_gap : int
type ctx = {
  owner_key : string;
  navigation_owner : Property_navigation.owner;
  block_uuid : string;
  block_id : int option;
  refresh : unit -> unit;
  is_page : bool;
  class_schema : bool;
  read_only : bool;
}
val commit_date_text : ctx -> string -> is_datetime:bool -> string -> unit
val closed_values_for_owner :
  block_uuid:string -> D.W.t list -> D.W.t list Js.Promise.t
val navigation_stops : ctx -> D.W.t -> Property_navigation.stop list
type rep_choice = {
  c_id : int;
  c_title : string;
  c_ident : string;
  c_done_title : string option;
}
type rep = {
  repeated : bool;
  freq : int;
  unit_id : int;
  type_id : int;
  when_id : int;
  prop_dbid : int;
  units : rep_choice list;
  types : rep_choice list;
  whens : rep_choice list;
  done_title : string;
  status_done_title : string;
}
val view :
  ?bind_edit:(Signal.scope -> (unit -> unit) -> unit) ->
  ?bind_toggle:(Signal.scope -> (unit -> unit) -> unit) ->
  ?panel_active:bool Signal.signal ->
  ?register_control:bool ->
  ?positioned:bool ->
  ?table_view:bool ->
  ?compact:bool ->
  ?bottom_pill:bool ->
  ?bottom_expanded:bool ->
  ?positioned_icon_size:float ->
  ?panel_indent:bool ->
  hover:bool Signal.state option -> ctx -> D.W.t -> Lui_elements.t
val reference_keys : D.W.t -> string list Js.Promise.t
val create_node : D.W.t -> string -> Wire.t Js.Promise.t
val navigation_id : ctx -> D.W.t -> string
val text_editor_scope : ctx -> string -> string
val read_only_in_table : D.W.t -> bool
val table_ref_values : Lui_elements.t list -> Lui_elements.t list
val table_date_link : Lui_elements.t -> Lui_elements.t
val with_refresh : table_view:bool -> ctx -> ctx
val node_view :
  positioned:bool ->
  ?register_control:bool ->
  ?surface:[ `Default | `Table | `Tag_cell ] ->
  ?bottom_pill:bool ->
  ?bottom_expanded:bool -> ctx -> D.W.t -> Lui_elements.t
val recycled_tag_cell :
  (ctx * D.W.t) Signal.signal -> Lui_elements.t
val node_items_source :
  block_uuid:string ->
  prop:D.W.t ->
  on_pick:(int -> unit) ->
  (D.W.t * D.W.t * string list) Js.Promise.t *
  Properties_select.item list Js.Promise.t *
  (string -> Properties_select.item list Js.Promise.t) *
  (string -> Properties_select.item list Js.Promise.t) option
val date_picker_content :
  ctx ->
  ident:string ->
  is_datetime:bool ->
  value:D.W.t ->
  on_value:(D.W.t -> unit) ->
  on_clear:(unit -> unit) ->
  register_flush:((unit -> unit) -> unit) ->
  on_dismiss:(unit -> unit) -> Lui_elements.t
val set_pending_edit :
  ?owner_key:string ->
  block_uuid:string ->
  ident:string -> value_uuid:string -> unit -> unit
val block_value_wrap :
  ?panel_indent:bool -> Lui_elements.t -> Lui_elements.t
val close_editor : (unit -> unit) ref
type active_edit
val active_editor : active_edit option ref
val pending_edit : (string option * string * string * string) option ref
val scalar_edit_cell : ?bind_edit:(Signal.scope -> (unit -> unit) -> unit) -> ?panel:bool -> ?register_control:bool -> ?bottom_pill:bool -> ?table_view:bool -> ctx -> D.W.t -> Lui_elements.t
val set_picker_value : ctx -> ident:string -> value:W.t -> unit
val parse_ms : string -> Dates.t option
val commit_or_cancel : ctx -> D.W.t -> string -> bool
val parse_date : string -> int option
val ms_of_value : D.W.t -> float option
val ymd_of_datetime_value : D.W.t -> (int * int * int) option
val choice_selected : D.W.t -> D.W.t -> bool
val choice_visible : D.W.t -> int list -> int list -> bool
val closed_value_icon_id : D.W.t -> string option
val date_view : ?panel_active:bool Signal.signal -> ?register_control:bool -> ?table_view:bool -> ?bottom_pill:bool -> ?bottom_expanded:bool -> ?raw_value:D.W.t -> hover:bool Signal.state option -> ctx -> D.W.t -> Lui_elements.t
val fetch_repeat : ctx -> ident:string -> is_datetime:bool -> (rep -> unit) -> unit
val repeat_column : ctx -> ident:string -> is_datetime:bool -> rep:rep option Signal.state -> Lui_elements.t

val asset_picker :
  block_uuids:string list -> ident:string -> many:bool ->
  close:(unit -> unit) -> refresh:(unit -> unit) -> Lui_elements.t
