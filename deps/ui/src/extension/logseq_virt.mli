module W = Webapi.Dom
module V = Virtualizer
module D = Web_dom
val identifier : string
val register : Lui_extension.extension_registry -> unit
val emit :
  ?key:string ->
  role:string ->
  props:(Lui_protocol.String_map.key * Lui_protocol.wire_value) list ->
  signal_props:(Lui_protocol.String_map.key *
                Lui_protocol.wire_value Signal.signal)
               list ->
  'a Lui_elements.el list -> Lui_elements.t
val region :
  ?key:string ->
  ?style_class:string ->
  ?data_attrs:(string * string) list ->
  ?style:string -> Lui_elements.t list -> Lui_elements.t
val container :
  ?key:string ->
  id:string ->
  ?style_class:string ->
  ?data_attrs:(string * string) list -> Lui_elements.t list -> Lui_elements.t
val spacer :
  ?key:string ->
  height_s:Lui_protocol.wire_value Signal.signal ->
  Lui_elements.t list -> Lui_elements.t
val row :
  ?key:string ->
  index_s:Lui_protocol.wire_value Signal.signal ->
  offset_s:Lui_protocol.wire_value Signal.signal ->
  Lui_elements.t list -> Lui_elements.t
type element = V.element
type mutation_observer
type observe_opts
type mutation_record
type resize_observer
type resize_entry
type touch
type touches
type listener_options
external set_timeout_id : (unit -> unit) -> int -> int = "setTimeout"
  [@@mel.scope "window"]
external clear_timeout : int -> unit = "clearTimeout"
  [@@mel.scope "window"]
type vrow = {
  v_index : int;
  v_key : string;
  v_start : float;
  v_preview : float option;
}
type vstate = { v_rows : vrow list; v_total : float; }
val instances : (string, V.t) Hashtbl.t
val key_scrollers : (string, string -> bool) Hashtbl.t
val instance_of : string -> V.t option
val scroll_to_index : string -> int -> ?align:string -> unit -> unit
val scroll_to_offset : string -> float -> unit
val fresh_id : unit -> string
val flush_now : unit -> unit
val force_virtualized : unit -> bool
type io
type io_opts
val sync : unit -> unit
val observe_projection_rows :
  Lui_ui.ui_context ->
  root_id:string ->
  on_measure:(string -> string -> string -> float -> unit) ->
  on_width_change:(float -> unit) -> unit
val rows_of : int ref -> V.t -> vrow list
val update_versions :
  ('a, int) Hashtbl.t ->
  key_of:('b -> 'a) ->
  same_item:('b -> 'b -> bool) -> 'b array -> 'b array -> bool
val attach :
  Lui_ui.ui_context ->
  vstate Signal.state ->
  float ref ->
  string ->
  string ->
  'a array ref ->
  (Block_selection.S.String_set.elt, int) Hashtbl.t ->
  ('a -> Block_selection.S.String_set.elt) ->
  int ->
  (int -> float) ->
  (unit -> Block_selection.S.String_set.elt option) ->
  (unit -> 'b Signal.signal option) ->
  'a array Signal.signal option ->
  ?can_preview:('a -> bool) ->
  ?on_projection_measure:(string -> string -> string -> float -> unit) ->
  ?on_projection_width:(float -> unit) ->
  ('a -> 'a -> bool) -> (unit -> unit) -> unit
val attach_window :
  Lui_ui.ui_context ->
  list_id:string ->
  label:string ->
  entry_href:string ->
  row_height:float ->
  request:(float -> unit) ->
  on_viewport:(float -> float -> (float -> unit) -> unit) -> unit
type virt_state = {
  mutable role : string;
  mutable index : int;
  mutable offset : float;
  mutable height : float;
  mutable style : string;
  mutable attr_names : string list;
}
val adapter : Lui_web_types.web_extension_adapter
