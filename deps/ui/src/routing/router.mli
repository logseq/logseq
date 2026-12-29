module SSet :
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
val parse_path : string -> Model.route
val parse_hash : unit -> Model.route
val repo : unit -> string
val fetch_block_zoom :
  ?publish_collapsed:(current:(unit -> bool) -> Editor_state.String_set.t -> unit) ->
  current:(unit -> bool) -> source_repo:string -> string -> Model.page option Js.Promise.t
val jump_to_anchor : string -> unit
val fetch_refs_blocks :
  ?source_repo:string -> Model.page -> Model.block list Js.Promise.t
val prepare_views :
  (current:(unit -> bool) ->
   ?linked_references:bool ->
   Model.route -> Model.page list -> (unit -> unit) Js.Promise.t)
  ref
type journal_request = { origin : Runtime.reload_origin; generation : int; }
val pane_journals : source_repo:string -> current:(unit -> bool) -> unit Js.Promise.t
val journal_summaries : Wire.t -> Model.page list
val load_journal_outline : Model.page -> unit Js.Promise.t
val go_to_journals_target : unit -> string Js.Promise.t
val loaded_route : Model.route option ref
val navigation_pending : unit -> bool
val load_page_ref :
  ?accept_missing:bool -> Model.route -> Wire.t -> unit Js.Promise.t
val open_sidebar_page : string -> Wire.t option -> unit
val navigate :
  ?boot_config:Wire.t ->
  ?sidebar_page:Wire.t option -> Model.route -> unit Js.Promise.t
val resolve :
  ?boot_config:Wire.t ->
  ?sidebar_page:Wire.t option -> ?record_history:bool -> unit -> unit
val leave_recycled_page : unit -> unit
val canonicalize_page : string -> unit
val saved_destination : unit -> string option
val resolve_initial :
  config:Wire.t -> on_ready:(unit -> unit) -> unit -> unit
val reload_timer : int ref
val reload : unit -> unit
val init : unit -> unit
val route_path : unit -> string
val journals_has_more : bool ref
val load_journals_owned : Runtime.reload_origin -> Runtime.reload_result Js.Promise.t
val loading_route : Model.route option ref
val fetch_blocks :
  ?source_repo:string ->
  ?current:(unit -> bool) ->
  ?initial_viewport:bool ->
  ?prime_queries:bool ->
  ?publish_collapsed:(current:(unit -> bool) -> SSet.t -> unit) ->
  Model.page -> Model.page Js.Promise.t
