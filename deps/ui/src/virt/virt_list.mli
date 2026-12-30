module D = Logseq_el
module P = Outliner_projection
val keyed :
  source:'a list Signal.signal ->
  key:('a -> 'b) ->
  cmp:('b -> 'b -> int) ->
  mount:('a Signal.signal ->
         ([< Lui_elements.list_slot ] as 'kind) Lui_elements.el) ->
  'kind Lui_elements.el
type section_measurements = {
  spacing_for : string -> float Signal.signal;
  on_row_measure : string -> string -> string -> float -> unit;
  on_width_change : float -> unit;
  observe_eager : Lui_ui.ui_context -> root_id:string -> unit;
}
val section_spacings :
  ?blocks_only:bool ->
  Lui_ui.ui_context ->
  minimum:float ->
  rows:P.row list Signal.signal Lazy.t -> section_measurements
val enabled : virtualize:bool -> int -> bool
type 'a window = { first : int; count : int; items : 'a array; }
val windowed :
  label:string ->
  entry_href:string ->
  row_height:float ->
  rows:(int * 'a) list Signal.signal ->
  count:int Signal.signal ->
  offset:'b ->
  request:(float -> unit) ->
  on_viewport:(float -> float -> (float -> unit) -> unit) ->
  key_of:('a -> string) ->
  render:('a -> Lui_elements.t) -> render_live:'c -> Lui_elements.t
val enabled_min : virtualize:bool -> min:int -> int -> bool
val list :
  ?prepaint:'a ->
  render:('b -> Lui_elements.t) ->
  ?preview:(('b -> float -> 'c Lui_elements.el) * ('b -> bool)) ->
  ?scroll_parent_id:string ->
  ?overscan:int ->
  ?estimate_size:(int -> float) ->
  ?initial_rows:int ->
  ?list_attrs:(string * string) list ->
  ?list_class:string ->
  ?pin_key:(unit -> string option) ->
  ?pin_sig:(unit -> 'd Signal.signal option) ->
  ?data_sig:(Lui_ui.ui_context -> 'b array Signal.signal option) ->
  ?on_end:(unit -> unit) ->
  ?on_projection_measure:(string -> string -> string -> float -> unit) ->
  ?on_projection_width:(float -> unit) ->
  ?same_item:('b -> 'b -> bool) ->
  key_of:('b -> string) -> 'b array -> Lui_elements.t
val table :
  initial_rows:int ->
  key_of:('a -> string) ->
  row_height:int ->
  items:'a list Signal.signal ->
  on_end:(unit -> unit) ->
  render_live:'c -> render:('a -> Lui_elements.t) -> Lui_elements.t
val table_windows_supported : unit -> bool
val deferred_row :
  scope:'a ->
  estimate:'b ->
  wrap:(Lui_elements.t -> 'c) -> (unit -> Lui_elements.t) -> 'c
val table_window_overscan : int
val rows_sig :
  key:('a -> Block_selection.S.String_set.elt) ->
  cmp:(Block_selection.S.String_set.elt ->
       Block_selection.S.String_set.elt -> int) ->
  mount:('a Signal.signal -> Lui_elements.general Lui_elements.el) ->
  ?preview:(('a -> float -> 'b Lui_elements.el) * ('a -> bool)) *
           Block_selection.S.String_set.elt Signal.signal ->
  ?on_end:(unit -> unit) ->
  ?initial_rows:int ->
  ?overscan:int ->
  ?on_projection_measure:(string -> string -> string -> float -> unit) ->
  ?on_projection_width:(float -> unit) ->
  estimate_size:('a -> float) -> 'a list Signal.signal -> Lui_elements.t
