val await_task : unit -> unit
val set_wakeup : (unit -> unit) -> unit
val enqueue : (unit -> unit) -> unit
val drain : unit -> unit
val drain_turn : unit -> unit
module Timer_deadlines :
  sig
    type elt = float * int
    type t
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
type timer = { deadline : float; callback : unit -> unit; }
val timer_time : unit -> float
val set_timeout : (unit -> unit) -> int -> int
val clear_timeout : int -> unit
val stop_timers : unit -> unit
val random_uuid : unit -> string
val set_window_size : float -> float -> unit
val inner_width : unit -> float
val inner_height : unit -> float
val set_titlebar_right : float -> unit
val titlebar_right_signal : scheduler:Signal.scheduler -> scope:Signal.scope -> int Signal.signal
val set_titlebar_left : float -> unit
val titlebar_left_signal :
  scheduler:Signal.scheduler -> scope:Signal.scope -> int Signal.signal
val disconnected : 'a -> 'b -> 'c
val host_op : (string -> string -> unit) ref
val set_host_op : (string -> string -> unit) -> unit
val request_window_close : unit -> unit
val open_url : string -> unit
val clipboard_write : string -> unit
val clipboard_write_request : string -> unit
val clipboard_read : unit -> unit
val dom_op : string -> string -> unit
val set_dark : bool -> unit
val prefers_dark : unit -> bool
val timers_lock : Mutex.t
val timers : (int, timer) Hashtbl.t
