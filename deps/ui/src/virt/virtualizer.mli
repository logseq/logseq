type element = Js.Json.t
type t
type options
type item
type fn
external element_scroll : fn = "elementScroll"
external observe_element_rect : fn = "observeElementRect"
external observe_element_offset : fn = "observeElementOffset"
external scroll_to_options :
  ?align:string -> ?behavior:string -> unit -> Js.Json.t = ""
external options :
  count:int ->
  getScrollElement:(unit -> element Js.Nullable.t) ->
  estimateSize:(int -> float) ->
  scrollToFn:fn ->
  observeElementRect:fn ->
  observeElementOffset:fn ->
  onChange:(t -> bool -> unit) ->
  getItemKey:(int -> string) ->
  overscan:int ->
  scrollMargin:float ->
  useAnimationFrameWithResizeObserver:bool ->
  ?measureElement:(element -> Js.Json.t -> t -> float) -> unit -> options
  = ""
external make : options -> t = "Virtualizer"
external did_mount : t -> unit -> unit = "_didMount"
external will_update : t -> unit = "_willUpdate"
external get_virtual_items : t -> item array = "getVirtualItems"
external measurements_cache : t -> item array = "measurementsCache"
external get_total_size : t -> float = "getTotalSize"
external set_options : t -> options -> unit = "setOptions"
external is_scrolling : t -> bool = "isScrolling"
external scroll_direction : t -> string Js.Nullable.t = "scrollDirection"
external measure_element : t -> element Js.Nullable.t -> unit
  = "measureElement"
external scroll_to_index : t -> int -> Js.Json.t -> unit = "scrollToIndex"
external scroll_to_offset : t -> float -> unit = "scrollToOffset"
external item_index : item -> int = "index"
external item_key : item -> string = "key"
external item_start : item -> float = "start"
external item_size : item -> float = "size"
external item_end : item -> float = "end"
