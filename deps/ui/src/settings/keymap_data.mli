type binding = { kind : string; data : string; keys : string list; }
type row = {
  label : string;
  title : string;
  unset : bool;
  bindings : binding list;
}
type item = Category of string | Shortcut of row
type shortcut = Unbound | Disabled | Binds of string list
module Command_map :
  sig
    type key = String.t
    type 'a t = 'a Map.Make(String).t
    val empty : 'a t
    val add : key -> 'a -> 'a t -> 'a t
    val add_to_list : key -> 'a -> 'a list t -> 'a list t
    val update : key -> ('a option -> 'a option) -> 'a t -> 'a t
    val singleton : key -> 'a -> 'a t
    val remove : key -> 'a t -> 'a t
    val merge :
      (key -> 'a option -> 'b option -> 'c option) -> 'a t -> 'b t -> 'c t
    val union : (key -> 'a -> 'a -> 'a option) -> 'a t -> 'a t -> 'a t
    val cardinal : 'a t -> int
    val bindings : 'a t -> (key * 'a) list
    val min_binding : 'a t -> key * 'a
    val min_binding_opt : 'a t -> (key * 'a) option
    val max_binding : 'a t -> key * 'a
    val max_binding_opt : 'a t -> (key * 'a) option
    val choose : 'a t -> key * 'a
    val choose_opt : 'a t -> (key * 'a) option
    val find : key -> 'a t -> 'a
    val find_opt : key -> 'a t -> 'a option
    val find_first : (key -> bool) -> 'a t -> key * 'a
    val find_first_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val find_last : (key -> bool) -> 'a t -> key * 'a
    val find_last_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val iter : (key -> 'a -> unit) -> 'a t -> unit
    val fold : (key -> 'a -> 'acc -> 'acc) -> 'a t -> 'acc -> 'acc
    val map : ('a -> 'b) -> 'a t -> 'b t
    val mapi : (key -> 'a -> 'b) -> 'a t -> 'b t
    val filter : (key -> 'a -> bool) -> 'a t -> 'a t
    val filter_map : (key -> 'a -> 'b option) -> 'a t -> 'b t
    val partition : (key -> 'a -> bool) -> 'a t -> 'a t * 'a t
    val split : key -> 'a t -> 'a t * 'a option * 'a t
    val is_empty : 'a t -> bool
    val is_singleton : 'a t -> bool
    val mem : key -> 'a t -> bool
    val equal : ('a -> 'a -> bool) -> 'a t -> 'a t -> bool
    val compare : ('a -> 'a -> int) -> 'a t -> 'a t -> int
    val for_all : (key -> 'a -> bool) -> 'a t -> bool
    val exists : (key -> 'a -> bool) -> 'a t -> bool
    val to_list : 'a t -> (key * 'a) list
    val of_list : (key * 'a) list -> 'a t
    val to_seq : 'a t -> (key * 'a) Seq.t
    val to_rev_seq : 'a t -> (key * 'a) Seq.t
    val to_seq_from : key -> 'a t -> (key * 'a) Seq.t
    val add_seq : (key * 'a) Seq.t -> 'a t -> 'a t
    val of_seq : (key * 'a) Seq.t -> 'a t
  end
val default_shortcuts : shortcut Command_map.t
val non_mac_default_shortcuts : shortcut Command_map.t
val quick_capture_id : string
type global_hotkey = { modifiers : int; key : string; }
val quick_capture_support : (string -> bool) option ref
val quick_capture_enabled : unit -> bool
val default_shortcut : Command_map.key -> shortcut
val has_custom_shortcuts : unit -> bool
val revision : unit -> int
val on_shortcuts_changed : ?scope:Signal.scope -> (int -> unit) -> unit
val read_storage : (unit -> shortcut Command_map.t * bool * shortcut Command_map.t option) ref
val reload_shortcuts : unit -> unit
val effective_shortcut : Command_map.key -> shortcut
val tooltip_keys : Command_map.key -> string
val tooltip_attrs : Command_map.key -> (string * string) list
val command_id : string -> string
val strokes : mac:bool -> string -> string list
val binding_of_data : mac:bool -> string -> binding
val row_with_shortcut : mac:bool -> row -> shortcut -> row
val custom : row -> bool
val quick_capture_hotkey : string -> global_hotkey option
val effective_quick_capture_hotkey : unit -> global_hotkey option
val matches_key :
  Command_map.key ->
  key:string -> meta:bool -> ctrl:bool -> shift:bool -> alt:bool -> bool
type chord = {
  mutable sequence : string list;
  mutable time : float;
  mutable version : int;
}
type key_match = No_match | Prefix | Command of string
val chord : unit -> chord
val reset_chord : chord -> unit
val match_key :
  ?timeout_ms:float ->
  chord ->
  ids:Command_map.key list ->
  key:string -> meta:bool -> ctrl:bool -> shift:bool -> alt:bool -> key_match
val match_event :
  ?editing:bool ->
  chord -> ids:Command_map.key list -> Ui_services.ev -> key_match
type bindings = (Command_map.key * shortcut option) list
type patch = (Command_map.key * Wire.t option * Wire.t option) list
type sources = { repo : string; global : patch; graph : patch }
type snapshot = Local of bindings | Scoped of sources
type compute = inherited:Wire.t -> shortcut Command_map.t -> Wire.t * bindings
val parse_user_shortcuts : Wire.t -> shortcut Command_map.t * bool
val update_storage :
  (restore:sources option -> on_saved:(snapshot -> unit) -> compute -> unit) ref
val save_shortcuts : bindings -> unit
val undo_shortcuts : ?expected:int -> ?on_saved:(snapshot -> unit) -> snapshot -> unit
val items : item list
val current_items : unit -> item list
val dispatch_items : unit -> item list
type filter = All | Custom | Unset | Disabled
val disabled : row -> bool
module Command_set :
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
val unique_rows : item list -> row list
val handler : row -> string
val global_handler : string -> bool
val command_handler : string -> string option
type conflicts = {
  exact : row list;
  prefix : row list;
  cross_context : row list;
}
val binding_conflicts : string -> string -> conflicts
val conflicting_rows : string -> string -> row list
val bindings : Command_map.key -> string list
val already_bound : Command_map.key -> string -> bool
val custom_binding_exists : string -> bool
val remove_binding :
  ?on_saved:(snapshot -> unit) -> Command_map.key -> string -> unit
val reassign_binding :
  ?on_saved:(snapshot -> unit) -> Command_map.key -> string -> unit
val reset_binding :
  ?on_saved:(snapshot -> unit) -> Command_map.key -> unit
val query_items : query:string -> label:(row -> string) -> item list
val count : ?query:string -> ?label:(row -> string) -> filter -> int
val visible_items :
  keep:(row -> bool) ->
  keystroke:string ->
  query:string -> filter:filter -> label:(row -> string) -> item list
