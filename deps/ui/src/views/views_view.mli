module D = Logseq_el
module V = Views_state
module Wr = Views_wire
module W = Wire
module I = I18n
module P = Views_popup
module A = Action
module M = Model
module Db = Views_db
type t = Lui_elements.t
val feature_of_kind : V.inst_kind -> string
val row_uuids_of : Wr.view_data -> string list
val body_el : ?equal:(V.vstate -> V.vstate -> bool) -> Views_head.V.inst -> t
val reference_section_visible : V.vstate -> bool
val view_el : Views_table.V.inst -> t
val query_content_key :
  V.vstate ->
  [> `Blank
   | `Custom of V.W.t
   | `Custom_error of string
   | `Empty
   | `Error of string
   | `Loading
   | `Scalar of W.t list
   | `Table ]
val query_content : V.inst -> V.vstate -> t
val query_view_el : V.inst -> t
val load_blocks :
  ?merge:bool ->
  ?metadata:bool ->
  ?fresh:(unit -> bool) ->
  ?on_error:(unit -> unit) ->
  ?finally:(unit -> unit) ->
  ?fetch_limit:int ->
  ?list_row_uuids:V.Sset.elt list ->
  ?breadcrumb_uuids:V.Sset.elt list ->
  V.inst -> V.Sset.elt list -> (unit -> unit) -> unit
val load_view_data :
  ?visible_rows:int -> ?fetch_limit:int ->
  ?row_offset:int ->
  ?built_in:bool ->
  ?on_ready:(V.vstate * (current:(unit -> bool) -> unit) *
             (bool * int * string list) option -> unit) ->
  ?resume:((unit -> unit) -> unit) ->
  ?selecting:bool ->
  ?reset_table_window:bool ->
  ?configure:(V.vstate -> V.vstate) ->
  ?after:(unit -> unit) -> V.inst -> unit
val run_query :
  ?visible_rows:int -> ?configure:(V.vstate -> V.vstate) ->
  ?after:(unit -> unit) -> V.inst -> unit
val watch_function :
  ?page_title:string ->
  Lui_ui.ui_context ->
  owner:string -> string -> Views_query.V.W.t Signal.signal
type prepared = {
  kind : V.inst_kind;
  owner : W.t;
  revision : int;
  create_on_mount : bool;
  state : V.vstate;
  collapse : current:(unit -> bool) -> unit;
  restore_watches : V.inst -> unit;
  remaining : (bool * int * string list) option;
}
val prepare :
  route:Model.route -> current:(unit -> bool) ->
  kind:V.inst_kind -> owner:V.W.t -> prepared Js.Promise.t
val publish_prepared :
  repo:string -> route:Model.route -> prepared list -> unit
val configured_query : page:Model.page -> W.t -> t
val query_settings_on_page :
  page_title:string option -> block_uuid:string -> t
val query_title_el : block_uuid:string -> title:t option -> t
val query_title_on_page :
  page_title:string option -> block_uuid:string -> title:t option -> t
val query_table_height : string -> int option
val query_view : ?page_title:string -> string -> t
val view : kind:V.inst_kind -> owner:W.t -> t
val route_view : virtualize:bool -> kind:V.inst_kind -> owner:W.t -> t
val toggle_query_editor : block_uuid:string -> unit
val query_caret_progress : from:float -> target:float -> float -> float
val query_insts : (string * string * string option, V.inst) Hashtbl.t
val query_caret_ops : float -> Lui_paint_ops.operation list
val refresh : ?visible_rows:int -> ?after:(unit -> unit) -> V.inst -> unit
val load_more_rows : V.inst -> unit
val ensure_default_view :
  ?on_ready:(V.vstate * (current:(unit -> bool) -> unit) *
             (bool * int * string list) option -> unit) ->
  ?defer_creation:bool -> V.inst -> unit
val rename_editor_box : V.inst -> Wr.view_ent -> Lui_elements.t * (unit -> bool)
val live : (int, V.inst) Hashtbl.t
val install_ops : unit -> unit

val query_preview : string -> Lui_elements.t option
