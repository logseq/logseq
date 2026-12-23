module D = Logseq_el
module I = I18n
module V = Views_state
module Wr = Views_wire
module W = Wire
module P = Views_popup
module L = Lui_protocol
type t = Lui_elements.t
val icon_el : ?cls:string -> string -> Lui_elements.t
val is_page_row : W.t -> bool
val column_of_property : W.t -> V.column option
val builtin_column :
  string ->
  string -> string -> ?disable_hide:bool -> ?many:bool -> unit -> V.column
val select_column : unit -> V.column
val page_title_column : unit -> V.column
val tags_column : unit -> V.column
val column_layout_min_width : V.inst -> V.vstate -> V.column -> int
val with_column_width :
  V.inst ->
  V.column -> Lui_elements.t -> Lui_elements.general Lui_elements.el
val created_column : unit -> V.column
val updated_column : unit -> V.column
val page_column : unit -> V.column
val column_of_ident : V.vstate -> string -> V.column option
val build_columns : ?state:V.vstate -> V.inst -> W.t list -> V.column list
val table_height : string list -> int
val visible_columns : V.vstate -> V.column list
val is_pinned : V.vstate -> V.column -> bool
val fmt_cell_value : V.column -> W.t -> string
val cell_value : W.t -> V.column -> W.t
val all_row_uuids : V.vstate -> V.Sset.elt list
val cell_id : V.inst -> group_key:string option -> string -> string -> string
val selected_uuids : V.inst -> string list
val set_column_hidden : V.inst -> V.column -> bool -> unit
val hideable_column : V.column -> bool
val gallery_configuration : V.inst -> V.vstate -> string option * string list
val gallery_dimensions : V.vstate -> string option * string list -> int * int
val ref_view : V.inst -> bool
val retains_flat_table : V.inst -> V.vstate -> bool
val error_el : title:string -> content:string -> Lui_elements.t
val breadcrumb_blocks : refs:Wire.t option -> Wire.t list -> Model.block list
val result_breadcrumb_row :
  ?shift_activate:(string -> unit) -> Model.block list -> Lui_elements.t
val foldable :
  V.inst ->
  key:string ->
  title:Lui_elements.t -> body:Lui_elements.t -> Lui_elements.t
val sort_menu_items : V.inst -> V.column -> P.menu_item list
type row_item = string * W.t
val ref_grouped_lines :
  V.inst -> V.vstate -> Wr.vrow_group list -> Lui_elements.t list
val result_el :
  ?list_row_prefix:(Block_selection.S.String_set.elt -> Lui_elements.t) ->
  V.inst -> V.vstate -> Lui_elements.t
val list_row_el : V.inst -> row_uuid:string -> blk:W.t -> t
val cell_content :
  ?bind_edit:(Signal.scope -> (unit -> unit) -> unit) ->
  ?bind_toggle:(Signal.scope -> (unit -> unit) -> unit) ->
  V.inst -> row_uuid:string -> blk:W.t -> V.column -> t
val block_line : V.inst -> V.vstate -> string -> Lui_elements.t
val ref_grouped_list_lines : V.inst -> V.vstate -> Wr.vrow_group_list list -> t list
val ref_header : V.inst -> key:string -> first:bool -> title:t -> t
val ref_group_body : V.inst -> string -> V.vstate -> (unit -> t list) -> t list
val reference_group_breadcrumb : V.vstate -> string -> t
val grouped_table : ?paginate:bool -> group_key:string -> V.inst -> rows:string list -> t
val action_bar : ?header_inset:float -> ?select_all:bool -> V.inst -> t
val item_cell : ?shown:bool Signal.signal -> ?in_row:int Signal.signal * string Signal.signal -> ?rows:(unit -> string list) -> reuse:bool -> group_key:string option -> V.inst -> (string * W.t) Signal.signal -> V.column -> t
val row_stream : ?paginate:bool -> ?live_rows:bool -> ?group_key:string -> V.inst -> V.column list -> string list -> t
val table_el : ?paginate:bool -> V.inst -> V.vstate -> t
val table_group_heading : V.inst -> V.vstate -> W.t -> t
val sortable : V.column -> bool
val header_cell_id : ?group_key:string -> V.inst -> V.column -> string
val add_row_footer : V.inst -> Lui_elements.t
val refs_count_column : unit -> V.column
val delete_selected : V.inst -> V.vstate -> (unit -> bool) -> unit -> unit
val title_cell : V.inst -> row_uuid:string -> blk:W.t -> V.column -> Lui_elements.t
val title_column : unit -> V.column

val query_preview : V.inst -> t
