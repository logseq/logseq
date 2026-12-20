module D = Web_dom
type viewer = Pdf_state.viewer
external event_bus : viewer -> Js.Json.t = "eventBus"
external viewer_el : viewer -> D.el = "viewer"
external container_el : viewer -> D.el = "container"
external pdf_document : viewer -> Js.Json.t = "pdfDocument"
external current_scale : viewer -> float = "currentScale"
external scale_value : viewer -> string option = "currentScaleValue"
external set_scale_value : viewer -> string -> unit = "currentScaleValue"
external current_page : viewer -> int = "currentPageNumber"
external set_current_page : viewer -> int -> unit = "currentPageNumber"
external pages_count : viewer -> int = "pagesCount"
external set_group_identity : viewer -> string -> unit = "$groupIdentity"
external set_in_system_window : viewer -> bool -> unit = "$inSystemWindow"
external get_page_view : viewer -> int -> Js.Json.t option = "getPageView"
external next_page : viewer -> unit = "nextPage"
external previous_page : viewer -> unit = "previousPage"
external cleanup : viewer -> unit = "cleanup"
external get_metadata : Js.Json.t -> Js.Json.t Js.Promise.t = "getMetadata"
external pv_canvas : Js.Json.t -> D.el = "canvas"
external pv_div : Js.Json.t -> D.el = "div"
external vp_scale : Js.Json.t -> float = "scale"
val doc_destroy : Js.Json.t -> unit Js.Promise.t
external bus_on : Js.Json.t -> string -> (Js.Json.t -> unit) -> unit = "on"
external bus_dispatch : Js.Json.t -> string -> Js.Json.t -> unit = "dispatch"
external get_selection : unit -> Js.Json.t = "getSelection"
external sel_is_collapsed : Js.Json.t -> bool = "isCollapsed"
external sel_range_at : Js.Json.t -> int -> Js.Json.t = "getRangeAt"
external sel_to_string : Js.Json.t -> string = "toString"
external range_common_ancestor : Js.Json.t -> Js.Json.t option
  = "commonAncestorContainer"
external el_contains : Js.Json.t -> Js.Json.t -> bool = "contains"
external dataset_page_number : D.el -> string option = "pageNumber"
external set_scroll_left : D.el -> float -> unit = "scrollLeft"
external doc_promise : Js.Json.t -> Js.Json.t Js.Promise.t = "promise"
external err_name : Js.Json.t -> string = "name"
external err_message : Js.Json.t -> string = "message"
external err_stack : Js.Json.t -> string option = "stack"
val json_f : Js.Json.t -> Js.Dict.key -> float option
val json_s : Js.Json.t -> Js.Dict.key -> string option
val scaled_to_vw_pos : viewer -> Model.hl -> Model.hl option
val vw_to_scaled :
  viewer ->
  page:int ->
  bounding:Model.hl_rect ->
  rects:Model.hl_rect list -> (Model.hl_rect * Model.hl_rect list) option
val vw_rect :
  left:float -> top:float -> width:float -> height:float -> Model.hl_rect
val get_bounding_rect : Model.hl_rect list -> Model.hl_rect option
val clear_all_selection : unit -> unit
val get_page_from_range : Js.Json.t -> (int * D.el) option
val get_range_rects : Js.Json.t -> D.el -> Model.hl_rect list
val fix_selection_text_breakline : string -> string
val scroll_to_highlight : viewer -> Model.hl -> unit
val zoom_in : viewer -> unit
val zoom_out : viewer -> unit
val adjust_viewer_size : viewer -> unit
val reset_viewer_auto : viewer -> unit
val calc_delta_rect_offset : D.rect -> D.el -> float * float
val gen_uuid : unit -> string
val active_keystroke : unit -> string option
val resolve_hls_layer : viewer -> int -> D.el option
external interact_unset : Js.Json.t -> unit = "unset"
val float_attr : Web_dom.el -> string -> float option
val interact_resizable :
  el:D.el ->
  on_start:(unit -> unit) ->
  on_move:(D.el -> float -> float -> float -> float -> unit) ->
  on_end:(unit -> unit) -> Js.Json.t option
val interact_draggable_resizer :
  el:D.el ->
  on_move:(float -> unit) ->
  on_start:(unit -> unit) -> on_end:(unit -> unit) -> Js.Json.t option
external num_pages : viewer -> int = "numPages"
external link_service : viewer -> Js.Json.t = "linkService"
external get_destination_hash : Js.Json.t -> Js.Json.t -> string
  = "getDestinationHash"
external go_to_destination : Js.Json.t -> Js.Json.t -> unit
  = "goToDestination"
external get_outline : Js.Json.t -> Js.Json.t Js.Promise.t = "getOutline"
external bus_off : Js.Json.t -> string -> (Js.Json.t -> unit) -> unit = "off"
val ( let* ) : 'a Js.Promise.t -> ('a -> 'b Js.Promise.t) -> 'b Js.Promise.t
val json_a : Js.Json.t -> Js.Dict.key -> Js.Json.t array option
val json_o : Js.Json.t -> Js.Dict.key -> Js.Json.t option
