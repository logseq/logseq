module V = Virtualizer
module D = Logseq_el
module Mounted_uuids :
  sig
    type elt = String.t
    type t = Set.Make(String).t
    val empty : t
    val add : elt -> t -> t
    val singleton : elt -> t
    val remove : elt -> t -> t
    val union : t -> t -> t
    val inter : t -> t -> t
    val disjoint : t -> t -> bool
    val diff : t -> t -> t
    val cardinal : t -> int
    val elements : t -> elt list
    val min_elt : t -> elt
    val min_elt_opt : t -> elt option
    val max_elt : t -> elt
    val max_elt_opt : t -> elt option
    val choose : t -> elt
    val choose_opt : t -> elt option
    val find : elt -> t -> elt
    val find_opt : elt -> t -> elt option
    val find_first : (elt -> bool) -> t -> elt
    val find_first_opt : (elt -> bool) -> t -> elt option
    val find_last : (elt -> bool) -> t -> elt
    val find_last_opt : (elt -> bool) -> t -> elt option
    val iter : (elt -> unit) -> t -> unit
    val fold : (elt -> 'acc -> 'acc) -> t -> 'acc -> 'acc
    val map : (elt -> elt) -> t -> t
    val filter : (elt -> bool) -> t -> t
    val filter_map : (elt -> elt option) -> t -> t
    val partition : (elt -> bool) -> t -> t * t
    val split : elt -> t -> t * bool * t
    val is_empty : t -> bool
    val is_singleton : t -> bool
    val mem : elt -> t -> bool
    val equal : t -> t -> bool
    val compare : t -> t -> int
    val subset : t -> t -> bool
    val for_all : (elt -> bool) -> t -> bool
    val exists : (elt -> bool) -> t -> bool
    val to_list : t -> elt list
    val of_list : elt list -> t
    val to_seq_from : elt -> t -> elt Seq.t
    val to_seq : t -> elt Seq.t
    val to_rev_seq : t -> elt Seq.t
    val add_seq : elt Seq.t -> t -> t
    val of_seq : elt Seq.t -> t
  end
type mounted_projection = {
  scheduler : Signal.scheduler;
  scope : string;
  counts : (string, int) Hashtbl.t;
  state : Mounted_uuids.t Signal.state;
  mutable mounted : Mounted_uuids.t;
  mutable users : int;
}
val mounted_projections : mounted_projection list ref
val all_mounted_uuids : Lui_ui.ui_context -> Mounted_uuids.elt list
val mounted_uuids :
  scope:string -> Lui_ui.ui_context -> Mounted_uuids.t Signal.signal
val track_mounted :
  scope:string ->
  uuid:Mounted_uuids.elt ->
  Lui_elements.general Lui_elements.el -> Lui_elements.t
type element = V.element
type intersection_observer
type io_opts
external entry_intersecting : Js.Json.t -> bool = "isIntersecting" [@@mel.get]
val main_rows :
  ?can_preview_page:(Outliner_projection.row -> bool) ->
  ?can_preview_journal:(Outliner_projection.row -> bool) ->
  ?can_preview_measured:(Outliner_projection.row -> bool) ->
  preview:'a ->
  mount:(measured:'b option ->
         Outliner_projection.row Signal.signal ->
         Lui_elements.general Lui_elements.el) ->
  estimate_height:'c ->
  estimate_block_height:'d ->
  active_key:'e ->
  on_scroll_target:(Lui_ui.ui_context -> string -> (unit -> unit) -> unit) ->
  on_window_target:'f ->
  on_end:(unit -> unit) ->
  Outliner_projection.t Signal.signal -> Lui_elements.general Lui_elements.el
val lazy_rows :
  ?on_end:(unit -> unit) ->
  ?initial_rows:int ->
  ?on_scroll_target:(Lui_ui.ui_context ->
                   string -> (unit -> unit) -> unit) ->
  ?editor_key:('b -> string) ->
  active_key:'a ->
  key:('b -> 'c) ->
  cmp:('c -> 'c -> int) ->
  mount:('b Signal.signal -> Lui_elements.general Lui_elements.el) ->
  estimate_height:'d -> 'b list Signal.signal -> Lui_elements.t
val lazy_children :
  key:string ->
  uuid:string ->
  min_height:float ->
  render:(unit -> Lui_elements.t) -> Lui_elements.t
