type element = Js.Json.t
type event = Js.Json.t
type rect = Js.Json.t
val prop : string -> Js.Json.t -> Js.Json.t
val str_prop : string -> Js.Json.t -> string option
val num_prop : string -> Js.Json.t -> float option
val document_el : element
val add_document_listener : string -> (event -> unit) -> bool -> unit
val key_ : event -> string option
val target : event -> element option
val prevent_default : event -> unit
val stop_propagation : event -> unit
val tag_name : element -> string
type attr_op = Aeq | Aprefix | Asuffix | Acontains | Apresent
type compound = {
  c_tag : string option;
  c_classes : string list;
  c_id : string option;
  c_attrs : (string * attr_op * string) list;
  c_nots : compound list;
}
val closest : element -> string -> element option
type overlay = {
  o_attrs : (string, string option) Hashtbl.t;
  mutable o_class : string option;
  mutable o_text : string option;
}
val node_id_of : element -> int option
type sstep = { s_comb : [ `Child | `Desc ]; s_comp : compound option; }
type export_target =
    [ `Block of string
    | `Blocks of string list
    | `Page
    | `Page_uuid of string ]
val request_png_export :
  (export_target ->
   transparent:bool ->
   current:(unit -> bool) ->
   complete:(((string * int * int) option, exn) result -> unit) ->
   unit)
  ref
type export_pdf_page_size = A4_pdf | Letter_pdf
val request_pdf_export :
  (export_target ->
   page_size:export_pdf_page_size ->
   current:(unit -> bool) ->
   complete:(((string * string option) option, exn) result -> unit) -> unit)
  ref
val doc_elements_provider : (unit -> Js.Json.t list) ref
val subtree_elements_provider : (int -> Js.Json.t list) ref
val node_by_id_provider :
  ((unit -> Js.Json.t list) * (string -> Js.Json.t option)) option ref
val simple_selector_provider :
  ((unit -> Js.Json.t list) * (string list -> string list -> all:bool -> Js.Json.t list)) option ref
val node_alive_provider : (int -> bool) ref
val node_snapshot_provider : (int -> Js.Json.t option) ref
val query_selector : element -> string -> element option
val query_selector_all : element -> string -> element list
val doc_query_selector : string -> element option
val doc_query_selector_all : string -> element list
val note_input_event : event -> unit
val get_attribute : element -> string -> string option
val default_event : open_link:(shift:bool -> string -> unit) -> string -> event -> unit
val value : element -> string
val set_value : element -> string -> unit
val set_selection_range : element -> int -> int -> unit
val set_text_content : element -> string -> unit
val focus : element -> unit
type segmenter = int
type rect_request = {
  resolve_rect : float * float * float * float -> unit;
  reject_rect : exn -> unit;
}
type rect_measurement = {
  mutable rect_pending_flag : bool;
  mutable rect_completed : int;
  mutable rect_consumed : int;
}
val measure_rect : [ `Id of string | `Element of element ] -> (float * float * float * float) Ui_task.t
val note_node_rect : Js.Json.t -> bool
val bounding_rect : element -> rect
val rect_pending : element -> bool
val add_natural_size_observer : (unit -> unit) -> unit
val prune_nodes : (int -> bool) -> unit
val note_node_natural_size : Js.Json.t -> unit
val natural_size_fetch : ?url:string -> element -> string -> float
val rect_left : rect -> float
val rect_top : rect -> float
val rect_right : rect -> float
val rect_bottom : rect -> float
val rect_height : rect -> float
val set_timeout : (unit -> unit) -> int -> unit
val clear_timeout : int -> unit
val dispatch_custom : string -> Js.Json.t -> unit
val element : Js.Json.t -> element
val event : Js.Json.t -> event
val style_set_property : element -> string -> string -> unit
val scroll_row_into_view : scroller:Js.Json.t -> row:Js.Json.t -> unit
val el_remove_attr : element -> string -> unit
val rect_width : rect -> float
val bool_prop : string -> Js.Json.t -> bool option
val payload_num : string -> string -> float option
val movement_x : Js.Json.t -> float
val movement_y : Js.Json.t -> float
val button : Js.Json.t -> int
val el_set_attr : element -> string -> string -> unit
val el_class_add : element -> string -> unit
val el_class_remove : element -> string -> unit
val el_scroll_into_view : ?edge:[ `Start | `End ] -> element -> unit
val el_scroll_by : element -> float -> float -> unit
val el_set_scroll_top : ?clamp:bool -> element -> float -> unit
val el_click : element -> unit
val el_select_text : element -> unit
val el_set_checked : element -> bool -> unit
val el_contains : element -> element -> bool
val connected : element -> bool
val el_id : element -> string
val el_editable : element -> bool
val el_checked : element -> bool
val el_scroll_top : element -> float
val el_scroll_height : element -> float
val el_client_height : element -> float
val el_offset_width : element -> float
val el_scroll_width : element -> float
val by_id : string -> element option
val note_active_node : int -> unit
val active_element : unit -> element option
val has_class : element -> string -> bool
val class_string : element -> string
val overlays : (int, overlay) Hashtbl.t
val overlay_get : int -> overlay
val live_fields : (string, string * int * int) Hashtbl.t
val reference_owners : (string, int) Hashtbl.t
val overlay_attr : element -> string -> string option option
val rect_store : (int, Js.Json.t) Hashtbl.t
val ref_rect_store : (string, Js.Json.t) Hashtbl.t
val ref_key_of : element -> string option
val natural_store : (int, Js.Json.t) Hashtbl.t
val rect_requests : (segmenter, rect_request) Hashtbl.t
val overlay_set_attr : int -> string -> string -> unit
val ancestors_of : element -> element list
val el_attr : element -> string -> string option
val query_selector_all_scoped : scope:element -> els:element list -> string -> element list
