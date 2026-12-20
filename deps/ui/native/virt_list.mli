type section_measurements = {
  spacing_for : string -> float Signal.signal;
  on_row_measure : string -> string -> string -> float -> unit;
  on_width_change : float -> unit;
  observe_eager : Lui_ui.ui_context -> root_id:string -> unit;
}
val section_spacings :
  ?blocks_only:bool ->
  Lui_ui.ui_context -> minimum:'a -> rows:'b -> section_measurements
module D = Logseq_el
val enabled_min : virtualize:bool -> min:'a -> 'a -> bool
val enabled : virtualize:bool -> int -> bool
val clamp_initial_rows : Lui_ui.ui_context -> int -> int
val lazy_spine : Lui_ui.ui_context -> bool
val lazy_row :
  ?node_key:string ->
  ?style_class:string ->
  ?pinned:(unit -> bool) ->
  ?visibility_changed:(bool -> unit) ->
  ?shared_extent:float Signal.state option ->
  key:string ->
  estimate_size:(int -> float) ->
  bool Signal.state ->
  bool Signal.signal -> (unit -> 'a Lui_elements.el) -> Lui_elements.t
type row_phase = Spacer of int | Interactive
type viewport = {
  set_exporting : bool -> unit;
  visible_gap : right:int -> y:float -> height:float -> bool;
  update :
    right:int -> y:float -> h:float -> height:float -> pinned:bool -> bool;
}
val has_view_rows : unit -> bool
val update_view_rows :
  rect_of:(int -> (float * float * int) option) ->
  height:float -> pinned:(int -> bool) -> bool
val set_exporting : bool -> unit
val list :
  ?prepaint:bool ->
  ?scroll_parent_id:string ->
  ?overscan:int ->
  ?estimate_size:(int -> float) ->
  ?initial_rows:int ->
  ?list_attrs:(string * string) list ->
  ?list_class:string ->
  ?pin_key:(unit -> string option) ->
  ?pin_sig:(unit -> 'b Signal.signal option) ->
  ?data_sig:(Lui_ui.ui_context -> 'a array Signal.signal option) ->
  ?on_end:(unit -> unit) ->
  ?same_item:('a -> 'a -> bool) ->
  key_of:('a -> string) ->
  render:('a -> Lui_elements.t) -> 'a array -> Lui_elements.t
type 'a window = { first : int; count : int; items : 'a array; }
val table_windows_supported : unit -> bool
val deferred_row :
  scope:string ->
  estimate:int ->
  wrap:(Lui_elements.t -> Lui_elements.t) ->
  (unit -> Lui_elements.t) -> Lui_elements.t
val table_window_overscan : int
val table :
  initial_rows:int ->
  key_of:'a ->
  row_height:int ->
  items:'b list Signal.signal ->
  on_end:(unit -> unit) ->
  render_live:(int Signal.signal ->
               'b Signal.signal -> Lui_elements.general Lui_elements.el) ->
  render:'c -> Lui_elements.t
val windowed :
  label:'a ->
  entry_href:'b ->
  row_height:float ->
  rows:(int * 'c) list Signal.signal ->
  count:int Signal.signal ->
  offset:float Signal.signal ->
  request:(float -> unit) ->
  on_viewport:(float -> float -> ('d -> unit) -> unit) ->
  key_of:'e ->
  render:'f ->
  render_live:('c Signal.signal -> Lui_elements.general Lui_elements.el) ->
  Lui_elements.t
val rows_sig :
  key:('a -> string) ->
  cmp:(string -> string -> int) ->
  mount:('a Signal.signal -> Lui_elements.t) ->
  ?preview:'b ->
  ?on_end:(unit -> unit) ->
  ?initial_rows:int ->
  ?overscan:'c ->
  ?on_projection_measure:(string -> string -> string -> float -> unit) ->
  ?on_projection_width:(float -> unit) ->
  estimate_size:('a -> float) -> 'a list Signal.signal -> Lui_elements.t
val table_windows : bool ref
val enable_table_windows : unit -> unit
val has_visible_spacer : height:float -> rect_of:(int -> (float * float * int) option) -> bool
