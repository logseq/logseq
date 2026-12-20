type el = Js.Json.t
type ev = Js.Json.t
type node_list
type rect
type clipboard_data
type mutation_observer
type mutation_record
type observe_opts
type el_set
external js_get : Js.Json.t -> string -> Js.Json.t = ""
external js_set : Js.Json.t -> string -> 'a -> unit = ""
val js_call2 : Js.Json.t -> string -> 'a -> 'b -> Js.Json.t
external json_parse : string -> Js.Json.t = "parse"
external parse_float : string -> float = "parseFloat"
val json_props : (Js.Dict.key * Js.Json.t) list -> Js.Json.t
val str_to_json : string -> Js.Json.t
external document_el : el = "document"
external document_element : el = "document.documentElement"
external document_body : el = "document.body"
external get_element_by_id : string -> el option = "getElementById"
external query_selector : string -> el option = "querySelector"
external element_at : float -> float -> el option = "elementFromPoint"
val doc_query : string -> el option
external query_selector_all_arr : string -> el array = "querySelectorAll"
val active_element : unit -> el option
external doc_client_width : float = "clientWidth"
val document_visible : unit -> bool
external create_element : string -> el = "createElement"
external create_text_node : string -> el = "createTextNode"
external add_document_listener : string -> (ev -> unit) -> bool -> unit
  = "addEventListener"
val on_document_event : string -> (ev -> unit) -> unit
external remove_document_listener : string -> (ev -> unit) -> bool -> unit
  = "removeEventListener"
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
external win_inner_height : float = "innerHeight"
external win_inner_width : float = "innerWidth"
external win_device_pixel_ratio : float option = "devicePixelRatio"
external win_scroll_x : float = "scrollX"
external win_scroll_y : float = "scrollY"
external win_prompt : string -> string option = "prompt"
external win_confirm : string -> bool = "confirm"
external win_open : string -> unit = "open"
external add_window_listener : string -> (ev -> unit) -> unit
  = "addEventListener"
external remove_window_listener : string -> (ev -> unit) -> unit
  = "removeEventListener"
external request_animation_frame : (unit -> unit) -> unit
  = "requestAnimationFrame"
external set_timeout_id : (unit -> unit) -> int -> int = "setTimeout"
external clear_timeout : int -> unit = "clearTimeout"
val set_timeout : (unit -> unit) -> int -> unit
val debounce : int -> (unit -> unit) -> unit
val later : ?ms:int -> (unit -> unit) -> unit
val prefers_dark : unit -> bool
external ev_key : ev -> string = "key"
external ev_shift : ev -> bool = "shiftKey"
external ev_ctrl : ev -> bool = "ctrlKey"
external ev_meta : ev -> bool = "metaKey"
external ev_alt : ev -> bool = "altKey"
external ev_repeat : ev -> bool = "repeat"
external ev_composing : ev -> bool = "isComposing"
external ev_input_type : ev -> string = "inputType"
external ev_key_code : ev -> int = "keyCode"
external ev_which : ev -> int = "which"
external ev_button : ev -> int = "button"
external ev_buttons : ev -> int = "buttons"
external ev_movement_x : ev -> float = "movementX"
external ev_movement_y : ev -> float = "movementY"
external ev_client_x : ev -> float = "clientX"
external ev_client_y : ev -> float = "clientY"
external ev_page_x : ev -> float = "pageX"
external ev_page_y : ev -> float = "pageY"
external ev_delta_y : ev -> float = "deltaY"
external ev_type : ev -> string = "type"
external ev_target : ev -> el option = "target"
val ev_target_title : ev -> string option
val event_str : ev -> string -> string
external ev_detail : ev -> Js.Json.t option = "detail"
external ev_clipboard : ev -> clipboard_data option = "clipboardData"
external ev_data_transfer : ev -> clipboard_data option = "dataTransfer"
external ev_prevent_default : ev -> unit = "preventDefault"
external ev_default_prevented : ev -> bool = "defaultPrevented"
external ev_stop_propagation : ev -> unit = "stopPropagation"
external ev_stop_immediate : ev -> unit = "stopImmediatePropagation"
external ev_touches_length : ev -> int = "length"
external ev_touch_item : ev -> int -> el = "item"
external cd_get_data : clipboard_data -> string -> string = "getData"
external cd_set_data : clipboard_data -> string -> string -> unit = "setData"
val cd_files : clipboard_data -> Js.Json.t array
external el_matches : el -> string -> bool = "matches"
external el_query : el -> string -> el option = "querySelector"
external el_query_all_arr : el -> string -> el array = "querySelectorAll"
external el_get_attr : el -> string -> string option = "getAttribute"
external el_set_attr : el -> string -> string -> unit = "setAttribute"
external el_has_attr : el -> string -> bool = "hasAttribute"
external el_remove_attr : el -> string -> unit = "removeAttribute"
external el_id : el -> string = "id"
external el_set_id : el -> string -> unit = "id"
external el_tag : el -> string = "tagName"
external el_node_name : el -> string = "nodeName"
external el_node_type : el -> int = "nodeType"
external el_class : el -> string = "className"
external el_set_class : el -> string -> unit = "className"
external el_class_add : el -> string -> unit = "add"
external el_class_remove : el -> string -> unit = "remove"
external el_class_toggle : el -> string -> bool -> unit = "toggle"
external el_class_contains : el -> string -> bool = "contains"
external el_text_content : el -> string = "textContent"
external el_set_text_content : el -> string -> unit = "textContent"
external el_inner_text : el -> string = "innerText"
external el_inner_html : el -> string = "innerHTML"
external el_set_inner_html : el -> string -> unit = "innerHTML"
external el_value : el -> string = "value"
external el_set_value : el -> string -> unit = "value"
external el_selection_start : el -> int = "selectionStart"
external el_selection_end : el -> int = "selectionEnd"
external el_set_selection_range : el -> int -> int -> unit
  = "setSelectionRange"
external el_select_text : el -> unit = "select"
val el_dom_id : el -> string option
val focus_dom_id : string -> unit
external el_blur : el -> unit = "blur"
external el_click : el -> unit = "click"
external el_checked : el -> bool = "checked"
external el_set_checked : el -> bool -> unit = "checked"
external el_set_placeholder : el -> string -> unit = "placeholder"
external el_set_type : el -> string -> unit = "type"
external el_append_child : el -> el -> unit = "appendChild"
external el_insert_before : el -> el -> el option -> unit = "insertBefore"
external el_insert_adjacent : el -> string -> el -> unit
  = "insertAdjacentElement"
external el_insert_adjacent_text : el -> string -> string -> unit
  = "insertAdjacentText"
external el_remove : el -> unit = "remove"
external el_replace_children : el -> unit = "replaceChildren"
external el_replace_with : el -> el -> unit = "replaceWith"
external el_contains : el -> el -> bool = "contains"
external el_parent : el -> el option = "parentElement"
external el_next_sibling : el -> el option = "nextElementSibling"
external el_first_child : el -> el option = "firstElementChild"
external el_children : el -> node_list = "children"
external el_child_nodes : el -> node_list = "childNodes"
external el_outer_html : el -> string = "outerHTML"
external el_body : el -> el option = "body"
external el_is_connected : el -> bool = "isConnected"
external el_scroll_into_view : el -> unit = "scrollIntoView"
external el_scroll_into_view_opts : el -> Js.Json.t -> unit
  = "scrollIntoView"
external el_scroll_left : el -> float = "scrollLeft"
external el_set_scroll_left : el -> float -> unit = "scrollLeft"
external el_scroll_width : el -> float = "scrollWidth"
external el_scroll_top : el -> float = "scrollTop"
external el_set_scroll_top : el -> float -> unit = "scrollTop"
external el_scroll_height : el -> float = "scrollHeight"
external el_client_height : el -> float = "clientHeight"
external el_client_width : el -> float = "clientWidth"
external el_offset_top : el -> float = "offsetTop"
external el_offset_left : el -> float = "offsetLeft"
external el_offset_height : el -> float = "offsetHeight"
external el_offset_width : el -> float = "offsetWidth"
external el_nat_width : el -> float = "naturalWidth"
external el_nat_height : el -> float = "naturalHeight"
external el_bounding_rect : el -> rect = "getBoundingClientRect"
external el_listen : el -> string -> (ev -> unit) -> bool -> unit
  = "addEventListener"
val el_on : el -> string -> (ev -> unit) -> unit
val el_on_once : el -> string -> (ev -> unit) -> unit
external el_remove_listener : el -> string -> (ev -> unit) -> unit
  = "removeEventListener"
external el_dispatch : el -> ev -> unit = "dispatchEvent"
external el_set_style_height : el -> string -> unit = "height"
external el_set_style_width : el -> string -> unit = "width"
external el_style_set_property : el -> string -> string -> unit
  = "setProperty"
external el_style_get_property : el -> string -> string = "getPropertyValue"
val doc_style_set_property : string -> string -> unit
val set_style : el -> string -> unit
external el_computed_style : el -> Js.Json.t = "getComputedStyle"
external style_get_property : Js.Json.t -> string -> string
  = "getPropertyValue"
val computed_style_str : el -> string -> string
val el_prop_string : Js.Json.t -> string -> string
external nl_length : node_list -> int = "length"
external nl_item : node_list -> int -> el option = "item"
external rect_left : rect -> float = "left"
external rect_top : rect -> float = "top"
external rect_right : rect -> float = "right"
external rect_bottom : rect -> float = "bottom"
external rect_width : rect -> float = "width"
external rect_height : rect -> float = "height"
val bounding_rect_fields : el -> float * float * float * float * float
val dispatch_custom : string -> Js.Json.t -> unit
type js_map
external new_js_map : unit -> js_map = "Map"
external js_map_has : js_map -> el -> bool = "has"
external js_map_set : js_map -> el -> 'a -> unit = "set"
external js_map_del : js_map -> el -> unit = "delete"
external js_map_each : js_map -> ('a -> el -> unit) -> unit = "forEach"
external new_observer : (unit -> unit) -> mutation_observer
  = "MutationObserver"
external rec_target : mutation_record -> el = "target"
external rec_removed : mutation_record -> node_list = "removedNodes"
external rec_type : mutation_record -> string = "type"
external mo_opts : childList:bool -> subtree:bool -> observe_opts = ""
external obs_observe : mutation_observer -> el -> observe_opts -> unit
  = "observe"
external obs_disconnect : mutation_observer -> unit = "disconnect"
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
external file_name : Js.Json.t -> string = "name"
external file_size : Js.Json.t -> float = "size"
external file_text : Js.Json.t -> string Js.Promise.t = "text"
external file_buffer : Js.Json.t -> Js.Typed_array.ArrayBuffer.t Js.Promise.t
  = "arrayBuffer"
val open_file_picker :
  ?accept:string ->
  ?multiple:bool -> ?directory:bool -> (Js.Json.t array -> unit) -> unit
external make_blob :
  Js.Typed_array.Uint8Array.t array -> Js.Json.t -> Webapi.Blob.t = "Blob"
external create_object_url : Webapi.Blob.t -> string = "createObjectURL"
external revoke_object_url : string -> unit = "revokeObjectURL"
val u8_of_buffer : Js.arrayBuffer -> string
val u8_to_bytes : Js.Typed_array.Uint8Array.t -> bytes
val binary_to_u8 : string -> Js.Typed_array.Uint8Array.t
type js_stream
val inflate_raw : string -> string Js.Promise.t
val download_binary : filename:string -> mime:string -> string -> unit
val download_text : filename:string -> mime:string -> string -> unit
type dir_handle
type file_handle
type writable_
external show_dir_picker : Js.Json.t -> dir_handle Js.Promise.t
  = "showDirectoryPicker"
val picker_supported : unit -> bool
external h_name : dir_handle -> string = "name"
external get_dir :
  dir_handle -> string -> Js.Json.t -> dir_handle Js.Promise.t
  = "getDirectoryHandle"
external get_file :
  dir_handle -> string -> Js.Json.t -> file_handle Js.Promise.t
  = "getFileHandle"
external fh_get_file : file_handle -> Js.Json.t Js.Promise.t = "getFile"
external fh_move : file_handle -> dir_handle -> string -> unit Js.Promise.t
  = "move"
external fh_writable : file_handle -> writable_ Js.Promise.t
  = "createWritable"
external w_write :
  writable_ -> Js.Typed_array.Uint8Array.t -> unit Js.Promise.t = "write"
external w_close : writable_ -> unit Js.Promise.t = "close"
external set_interval : (unit -> unit) -> int -> int = "setInterval"
external clear_interval : int -> unit = "clearInterval"
val decode_u8 : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
val str_to_u8 : string -> Js.Typed_array.Uint8Array.t
