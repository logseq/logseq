module W = Webapi.Dom
external el_json : W.Element.t -> Js.Json.t = "%identity"
val register : Lui_extension.extension_registry -> unit
type range_t
type domrect
type rect_list
type animation
type run_index
type run_span = int * int * string
type ed_state = {
  mutable block_id : string;
  mutable runs : run_span array;
  mutable caret_off : int;
  mutable caret_upstream : bool;
  mutable composing : bool;
  mutable on_mousedown : (Js.Json.t -> unit) option;
  mutable dragging : bool;
  mutable on_mousemove : (Js.Json.t -> unit) option;
  mutable on_mouseup : (Js.Json.t -> unit) option;
  mutable on_dblclick : (Js.Json.t -> unit) option;
  mutable drag_off : int;
  mutable input_rect : Edit_input.rect option;
  mutable run_snapshot : (Js.Json.t array * run_index) option;
  mutable caret_animations : (W.Element.t * animation array) option;
}
type frect = { fx : float; fy : float; fh : float; }
val position_input : string -> Edit_input.rect -> unit
val identifier : string
val adapter : Lui_web_types.web_extension_adapter
val web_profile : Lui_protocol.platform_profile
val create : int -> W.Document.t -> (string -> Lui_protocol.wire_value Lui_protocol.String_map.t -> unit) -> W.Element.t
val set_property : W.Element.t -> string -> Lui_protocol.wire_value -> unit
val cleanup : W.Element.t -> unit
val on_keydown : W.Element.t -> Js.Json.t -> unit
val restart_caret_on_keydown : Js.Json.t -> unit
val parse_runs : string -> run_span array
val conduit : string -> Edit_input.conduit option
