type el = Js.Json.t
type ev = Js.Json.t
type node_list
type rect
type clipboard_data
type mutation_observer
type mutation_record
type observe_opts
type el_set
external js_get : Js.Json.t -> string -> Js.Json.t = "" [@@mel.get_index]
external js_set : Js.Json.t -> string -> 'a -> unit = ""
  [@@mel.set_index]
val js_call2 : Js.Json.t -> string -> 'a -> 'b -> Js.Json.t
external json_parse : string -> Js.Json.t = "parse" [@@mel.scope "JSON"]
external parse_float : string -> float = "parseFloat"
  [@@mel.scope "window"]
val json_props : (Js.Dict.key * Js.Json.t) list -> Js.Json.t
val str_to_json : string -> Js.Json.t
external document_el : el = "document"
external document_element : el = "document.documentElement"
external document_body : el = "document.body"
external get_element_by_id : string -> el option = "getElementById"
  [@@mel.scope "document"] [@@mel.return nullable]
external query_selector : string -> el option = "querySelector"
  [@@mel.scope "document"] [@@mel.return nullable]
external element_at : float -> float -> el option = "elementFromPoint"
  [@@mel.scope "document"] [@@mel.return nullable]
val doc_query : string -> el option
external query_selector_all_arr : string -> el array = "querySelectorAll"
  [@@mel.scope "document"]
val active_element : unit -> el option
external doc_client_width : float = "clientWidth"
  [@@mel.scope "document.documentElement"]
val document_visible : unit -> bool
external create_element : string -> el = "createElement"
  [@@mel.scope "document"]
external create_text_node : string -> el = "createTextNode"
  [@@mel.scope "document"]
external add_document_listener :
  string -> (ev -> unit) -> bool -> unit = "addEventListener"
  [@@mel.scope "document"]
val on_document_event : string -> (ev -> unit) -> unit
external remove_document_listener : string -> (ev -> unit) -> bool -> unit
  = "removeEventListener" [@@mel.scope "document"]
val set_document_title : string -> unit
val el_dataset_set : el -> string -> string -> unit
val el_dataset_get : el -> string -> string option
val el_dataset_del : el -> string -> unit
val doc_set_lang : string -> unit
val doc_set_data : string -> string -> unit
val body_set_data : string -> string -> unit
val body_rm_data : string -> unit
val doc_add_class : string -> unit
val doc_rm_class : string -> unit
val body_add_class : string -> unit
val body_rm_class : string -> unit
external win_inner_height : float = "innerHeight" [@@mel.scope "window"]
external win_inner_width : float = "innerWidth" [@@mel.scope "window"]
external win_device_pixel_ratio : float option = "devicePixelRatio" [@@mel.scope "window"]
external win_scroll_x : float = "scrollX" [@@mel.scope "window"]
external win_scroll_y : float = "scrollY" [@@mel.scope "window"]
external win_prompt : string -> string option = "prompt"
  [@@mel.scope "window"] [@@mel.return nullable]
external win_confirm : string -> bool = "confirm" [@@mel.scope "window"]
external win_open : string -> unit = "open" [@@mel.scope "window"]
external add_window_listener : string -> (ev -> unit) -> unit
  = "addEventListener" [@@mel.scope "window"]
external remove_window_listener : string -> (ev -> unit) -> unit
  = "removeEventListener" [@@mel.scope "window"]
external request_animation_frame : (unit -> unit) -> unit
  = "requestAnimationFrame" [@@mel.scope "window"]
external set_timeout_id : (unit -> unit) -> int -> int = "setTimeout"
  [@@mel.scope "window"]
external clear_timeout : int -> unit = "clearTimeout"
  [@@mel.scope "window"]
val set_timeout : (unit -> unit) -> int -> unit
val debounce : int -> (unit -> unit) -> unit
val later : ?ms:int -> (unit -> unit) -> unit
val prefers_dark : unit -> bool
external ev_key : ev -> string = "key" [@@mel.get]
external ev_shift : ev -> bool = "shiftKey" [@@mel.get]
external ev_ctrl : ev -> bool = "ctrlKey" [@@mel.get]
external ev_meta : ev -> bool = "metaKey" [@@mel.get]
external ev_alt : ev -> bool = "altKey" [@@mel.get]
external ev_repeat : ev -> bool = "repeat" [@@mel.get]
external ev_composing : ev -> bool = "isComposing" [@@mel.get]
external ev_input_type : ev -> string = "inputType" [@@mel.get]
external ev_key_code : ev -> int = "keyCode" [@@mel.get]
external ev_which : ev -> int = "which" [@@mel.get]
external ev_button : ev -> int = "button" [@@mel.get]
external ev_buttons : ev -> int = "buttons" [@@mel.get]
external ev_movement_x : ev -> float = "movementX" [@@mel.get]
external ev_movement_y : ev -> float = "movementY" [@@mel.get]
external ev_client_x : ev -> float = "clientX" [@@mel.get]
external ev_client_y : ev -> float = "clientY" [@@mel.get]
external ev_page_x : ev -> float = "pageX" [@@mel.get]
external ev_page_y : ev -> float = "pageY" [@@mel.get]
external ev_delta_y : ev -> float = "deltaY" [@@mel.get]
external ev_type : ev -> string = "type" [@@mel.get]
external ev_target : ev -> el option = "target"
  [@@mel.get] [@@mel.return nullable]
val ev_target_title : ev -> string option
val event_str : ev -> string -> string
external ev_detail : ev -> Js.Json.t option = "detail"
  [@@mel.get] [@@mel.return nullable]
external ev_clipboard : ev -> clipboard_data option = "clipboardData"
  [@@mel.get] [@@mel.return nullable]
external ev_data_transfer : ev -> clipboard_data option = "dataTransfer"
  [@@mel.get] [@@mel.return nullable]
external ev_prevent_default : ev -> unit = "preventDefault" [@@mel.send]
external ev_default_prevented : ev -> bool = "defaultPrevented" [@@mel.get]
external ev_stop_propagation : ev -> unit = "stopPropagation"
  [@@mel.send]
external ev_stop_immediate : ev -> unit = "stopImmediatePropagation"
  [@@mel.send]
external ev_touches_length : ev -> int = "length"
  [@@mel.scope "touches"] [@@mel.get]
external ev_touch_item : ev -> int -> el = "item"
  [@@mel.scope "touches"] [@@mel.send]
external cd_get_data : clipboard_data -> string -> string = "getData"
  [@@mel.send]
external cd_set_data : clipboard_data -> string -> string -> unit
  = "setData" [@@mel.send]
val cd_files : clipboard_data -> Js.Json.t array
external el_matches : el -> string -> bool = "matches" [@@mel.send]
external el_query : el -> string -> el option = "querySelector"
  [@@mel.send] [@@mel.return nullable]
external el_query_all_arr : el -> string -> el array = "querySelectorAll"
  [@@mel.send]
external el_get_attr : el -> string -> string option = "getAttribute"
  [@@mel.send] [@@mel.return nullable]
external el_set_attr : el -> string -> string -> unit = "setAttribute"
  [@@mel.send]
external el_has_attr : el -> string -> bool = "hasAttribute" [@@mel.send]
external el_remove_attr : el -> string -> unit = "removeAttribute"
  [@@mel.send]
external el_id : el -> string = "id" [@@mel.get]
external el_set_id : el -> string -> unit = "id" [@@mel.set]
external el_tag : el -> string = "tagName" [@@mel.get]
external el_node_name : el -> string = "nodeName" [@@mel.get]
external el_node_type : el -> int = "nodeType" [@@mel.get]
external el_class : el -> string = "className" [@@mel.get]
external el_set_class : el -> string -> unit = "className" [@@mel.set]
external el_class_add : el -> string -> unit = "add"
  [@@mel.send] [@@mel.scope "classList"]
external el_class_remove : el -> string -> unit = "remove"
  [@@mel.send] [@@mel.scope "classList"]
external el_class_toggle : el -> string -> bool -> unit = "toggle"
  [@@mel.send] [@@mel.scope "classList"]
external el_class_contains : el -> string -> bool = "contains"
  [@@mel.send] [@@mel.scope "classList"]
external el_text_content : el -> string = "textContent" [@@mel.get]
external el_set_text_content : el -> string -> unit = "textContent"
  [@@mel.set]
external el_inner_text : el -> string = "innerText" [@@mel.get]
external el_inner_html : el -> string = "innerHTML" [@@mel.get]
external el_set_inner_html : el -> string -> unit = "innerHTML"
  [@@mel.set]
external el_value : el -> string = "value" [@@mel.get]
external el_set_value : el -> string -> unit = "value" [@@mel.set]
external el_selection_start : el -> int = "selectionStart" [@@mel.get]
external el_selection_end : el -> int = "selectionEnd" [@@mel.get]
external el_set_selection_range : el -> int -> int -> unit
  = "setSelectionRange" [@@mel.send]
external el_select_text : el -> unit = "select" [@@mel.send]
val el_dom_id : el -> string option
val focus_dom_id : string -> unit
external el_blur : el -> unit = "blur" [@@mel.send]
external el_click : el -> unit = "click" [@@mel.send]
external el_checked : el -> bool = "checked" [@@mel.get]
external el_set_checked : el -> bool -> unit = "checked" [@@mel.set]
external el_set_placeholder : el -> string -> unit = "placeholder"
  [@@mel.set]
external el_set_type : el -> string -> unit = "type" [@@mel.set]
external el_append_child : el -> el -> unit = "appendChild" [@@mel.send]
external el_insert_before : el -> el -> el option -> unit = "insertBefore"
  [@@mel.send]
external el_insert_adjacent : el -> string -> el -> unit
  = "insertAdjacentElement" [@@mel.send]
external el_insert_adjacent_text : el -> string -> string -> unit
  = "insertAdjacentText" [@@mel.send]
external el_remove : el -> unit = "remove" [@@mel.send]
external el_replace_children : el -> unit = "replaceChildren" [@@mel.send]
external el_replace_with : el -> el -> unit = "replaceWith" [@@mel.send]
external el_contains : el -> el -> bool = "contains" [@@mel.send]
external el_parent : el -> el option = "parentElement"
  [@@mel.get] [@@mel.return nullable]
external el_next_sibling : el -> el option = "nextElementSibling"
  [@@mel.get] [@@mel.return nullable]
external el_first_child : el -> el option = "firstElementChild"
  [@@mel.get] [@@mel.return nullable]
external el_children : el -> node_list = "children" [@@mel.get]
external el_child_nodes : el -> node_list = "childNodes" [@@mel.get]
external el_outer_html : el -> string = "outerHTML" [@@mel.get]
external el_body : el -> el option = "body" [@@mel.get]
  [@@mel.return nullable]
external el_is_connected : el -> bool = "isConnected" [@@mel.get]
external el_scroll_into_view : el -> unit = "scrollIntoView" [@@mel.send]
external el_scroll_into_view_opts : el -> Js.Json.t -> unit
  = "scrollIntoView" [@@mel.send]
external el_scroll_left : el -> float = "scrollLeft" [@@mel.get]
external el_set_scroll_left : el -> float -> unit = "scrollLeft" [@@mel.set]
external el_scroll_width : el -> float = "scrollWidth" [@@mel.get]
external el_scroll_top : el -> float = "scrollTop" [@@mel.get]
external el_set_scroll_top : el -> float -> unit = "scrollTop" [@@mel.set]
external el_scroll_height : el -> float = "scrollHeight" [@@mel.get]
external el_client_height : el -> float = "clientHeight" [@@mel.get]
external el_client_width : el -> float = "clientWidth" [@@mel.get]
external el_offset_top : el -> float = "offsetTop" [@@mel.get]
external el_offset_left : el -> float = "offsetLeft" [@@mel.get]
external el_offset_height : el -> float = "offsetHeight" [@@mel.get]
external el_offset_width : el -> float = "offsetWidth" [@@mel.get]
external el_nat_width : el -> float = "naturalWidth" [@@mel.get]
external el_nat_height : el -> float = "naturalHeight" [@@mel.get]
external el_bounding_rect : el -> rect = "getBoundingClientRect"
  [@@mel.send]
external el_listen : el -> string -> (ev -> unit) -> bool -> unit
  = "addEventListener" [@@mel.send]
val el_on : el -> string -> (ev -> unit) -> unit
val el_on_once : el -> string -> (ev -> unit) -> unit
external el_remove_listener : el -> string -> (ev -> unit) -> unit
  = "removeEventListener" [@@mel.send]
external el_dispatch : el -> ev -> unit = "dispatchEvent" [@@mel.send]
external el_set_style_height : el -> string -> unit = "height"
  [@@mel.set] [@@mel.scope "style"]
external el_set_style_width : el -> string -> unit = "width"
  [@@mel.set] [@@mel.scope "style"]
external el_style_set_property : el -> string -> string -> unit
  = "setProperty" [@@mel.scope "style"] [@@mel.send]
external el_style_get_property : el -> string -> string
  = "getPropertyValue" [@@mel.send] [@@mel.scope "style"]
val doc_style_set_property : string -> string -> unit
val set_style : el -> string -> unit
external el_computed_style : el -> Js.Json.t = "getComputedStyle"
  [@@mel.scope "window"]
external style_get_property : Js.Json.t -> string -> string
  = "getPropertyValue" [@@mel.send]
val computed_style_str : el -> string -> string
val el_prop_string : Js.Json.t -> string -> string
external nl_length : node_list -> int = "length" [@@mel.get]
external nl_item : node_list -> int -> el option = "item" [@@mel.send]
  [@@mel.return nullable]
external rect_left : rect -> float = "left" [@@mel.get]
external rect_top : rect -> float = "top" [@@mel.get]
external rect_right : rect -> float = "right" [@@mel.get]
external rect_bottom : rect -> float = "bottom" [@@mel.get]
external rect_width : rect -> float = "width" [@@mel.get]
external rect_height : rect -> float = "height" [@@mel.get]
val bounding_rect_fields : el -> float * float * float * float * float
val dispatch_custom : string -> Js.Json.t -> unit
type js_map
external new_js_map : unit -> js_map = "Map" [@@mel.new]
external js_map_has : js_map -> el -> bool = "has" [@@mel.send]
external js_map_set : js_map -> el -> 'a -> unit = "set" [@@mel.send]
external js_map_del : js_map -> el -> unit = "delete" [@@mel.send]
external js_map_each : js_map -> ('a -> el -> unit) -> unit = "forEach"
  [@@mel.send]
external new_observer : (unit -> unit) -> mutation_observer
  = "MutationObserver" [@@mel.new]
external rec_target : mutation_record -> el = "target" [@@mel.get]
external rec_removed : mutation_record -> node_list = "removedNodes"
  [@@mel.get]
external rec_type : mutation_record -> string = "type" [@@mel.get]
external mo_opts : childList:bool -> subtree:bool -> observe_opts = ""
  [@@mel.obj]
external obs_observe : mutation_observer -> el -> observe_opts -> unit
  = "observe" [@@mel.send]
external obs_disconnect : mutation_observer -> unit = "disconnect"
  [@@mel.send]
val for_each_selector : string -> (el -> unit) -> unit
val nl_find : node_list -> string -> el option
val for_each_touched : el list -> string -> (el -> unit) -> unit
type doc_scan = {
  ds_run_if : mutation_record array -> bool;
  ds_scan : el list -> unit;
  ds_sync : bool;
}
val register_doc_scan :
  ?run_if:(mutation_record array -> bool) ->
  ?sync:bool -> (el list -> unit) -> unit
val ensure_dom_fixups : unit -> unit
val is_element : el -> bool
val el_closest : el -> string -> el option
val closest_sel : string -> el option -> el option
val is_editable_target : el option -> bool
val el_focus : el -> unit
val scroll_row_into_view : scroller:el -> row:el -> unit
val h :
  ?tag:string ->
  ?cls:string ->
  ?attrs:(string * string) list ->
  ?text:string ->
  ?title_:string ->
  ?on_click:(ev -> unit) ->
  ?on_input:(ev -> unit) ->
  ?on_keydown:(ev -> unit) ->
  ?on_mousedown:(ev -> unit) -> ?children:el list -> unit -> el
val append_all : el -> el list -> unit
val child_text : string -> string -> string -> el -> el
val on_click : el -> (ev -> unit) -> unit
val button_cls :
  ?variant:string -> ?size:string -> ?cls:string -> unit -> string
val svg_ns_el : string -> el
val icon : ?size:float -> ?cls:string -> string -> el
external file_name : Js.Json.t -> string = "name" [@@mel.get]
external file_size : Js.Json.t -> float = "size" [@@mel.get]
external file_text : Js.Json.t -> string Js.Promise.t = "text"
  [@@mel.send]
external file_buffer :
  Js.Json.t -> Js.Typed_array.ArrayBuffer.t Js.Promise.t = "arrayBuffer"
  [@@mel.send]
val open_file_picker :
  ?accept:string ->
  ?multiple:bool -> ?directory:bool -> (Js.Json.t array -> unit) -> unit
external make_blob :
  Js.Typed_array.Uint8Array.t array -> Js.Json.t -> Webapi.Blob.t =
  "Blob" [@@mel.new]
external create_object_url : Webapi.Blob.t -> string = "createObjectURL"
  [@@mel.scope "URL"]
external revoke_object_url : string -> unit = "revokeObjectURL"
  [@@mel.scope "URL"]
val u8_of_buffer : Js.arrayBuffer -> string
val u8_to_bytes : Js.Typed_array.Uint8Array.t -> bytes
val binary_to_u8 : string -> Js.Typed_array.Uint8Array.t
type js_stream
val inflate_raw : expected_size:int -> string -> string Js.Promise.t
val download_blob_parts : filename:string -> mime:string -> Js.Typed_array.Uint8Array.t array -> unit
val download_blob : filename:string -> mime:string -> Js.Typed_array.Uint8Array.t -> unit
val download_binary : filename:string -> mime:string -> string -> unit
val download_text : filename:string -> mime:string -> string -> unit
type dir_handle
type file_handle
type writable_
external show_dir_picker : Js.Json.t -> dir_handle Js.Promise.t =
  "showDirectoryPicker" [@@mel.scope "window"]
val picker_supported : unit -> bool
external h_name : dir_handle -> string = "name" [@@mel.get]
external get_dir :
  dir_handle -> string -> Js.Json.t -> dir_handle Js.Promise.t =
  "getDirectoryHandle" [@@mel.send]
external get_file :
  dir_handle -> string -> Js.Json.t -> file_handle Js.Promise.t =
  "getFileHandle" [@@mel.send]
external fh_get_file : file_handle -> Js.Json.t Js.Promise.t =
  "getFile" [@@mel.send]
external fh_move :
  file_handle -> dir_handle -> string -> unit Js.Promise.t = "move"
  [@@mel.send]
external fh_writable : file_handle -> writable_ Js.Promise.t =
  "createWritable" [@@mel.send]
external w_write :
  writable_ -> Js.Typed_array.Uint8Array.t -> unit Js.Promise.t =
  "write" [@@mel.send]
external w_close : writable_ -> unit Js.Promise.t = "close" [@@mel.send]
external set_interval : (unit -> unit) -> int -> int =
  "setInterval" [@@mel.scope "window"]
external clear_interval : int -> unit = "clearInterval"
  [@@mel.scope "window"]
val decode_u8 : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
val str_to_u8 : string -> Js.Typed_array.Uint8Array.t
