type element = Js.Json.t
type t
type options
type item
type fn
external element_scroll : fn = "elementScroll"
  [@@mel.module "@tanstack/virtual-core"]
external observe_element_rect : fn = "observeElementRect"
  [@@mel.module "@tanstack/virtual-core"]
external observe_element_offset : fn = "observeElementOffset"
  [@@mel.module "@tanstack/virtual-core"]
external scroll_to_options :
  ?align:string -> ?behavior:string -> unit -> Js.Json.t = "" [@@mel.obj]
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
  initialOffset:float ->
  (* defer ResizeObserver work (rect + item measurement) to the next
     frame so layout written by onChange cannot re-trigger observers in
     the same delivery ("ResizeObserver loop completed with undelivered
     notifications") *)
  useAnimationFrameWithResizeObserver:bool ->
  (* (element, entry, instance) -> size; entry is the
     ResizeObserverEntry when the library observes resizes, undefined in
     the MutationObserver-driven path *)
  ?measureElement:(element -> Js.Json.t -> t -> float) ->
  unit -> options = "" [@@mel.obj]
external make : options -> t = "Virtualizer"
  [@@mel.new] [@@mel.module "@tanstack/virtual-core"]
external did_mount : t -> unit -> unit = "_didMount" [@@mel.send]
external will_update : t -> unit = "_willUpdate" [@@mel.send]
external get_virtual_items : t -> item array = "getVirtualItems"
  [@@mel.send]
external measurements_cache : t -> item array = "measurementsCache"
  [@@mel.get]
external get_total_size : t -> float = "getTotalSize" [@@mel.send]
external set_options : t -> options -> unit = "setOptions" [@@mel.send]
external is_scrolling : t -> bool = "isScrolling" [@@mel.get]
external scroll_direction : t -> string Js.Nullable.t = "scrollDirection" [@@mel.get]
external measure_element : t -> element Js.Nullable.t -> unit
  = "measureElement" [@@mel.send]
external resize_item : t -> int -> float -> unit = "resizeItem" [@@mel.send]

external scroll_to_index : t -> int -> Js.Json.t -> unit
  = "scrollToIndex" [@@mel.send]
external scroll_to_offset : t -> float -> unit = "scrollToOffset"
  [@@mel.send]
external item_index : item -> int = "index" [@@mel.get]
external item_key : item -> string = "key" [@@mel.get]
external item_start : item -> float = "start" [@@mel.get]
external item_size : item -> float = "size" [@@mel.get]
external item_end : item -> float = "end" [@@mel.get]
