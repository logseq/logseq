module Recent_blocks :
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
type t = {
  tab : string;
  query : string;
  past : string list;
  future : string list;
  journal_uuid : string option;
  date_format : string;
  date_format_saving : bool;
  tick : int;
  highlight_recent : bool;
  recent_days : int;
  recent_blocks : Recent_blocks.t;
}
val initial : t
val st : t Signal.state option ref
val mount : Lui_ui.ui_context -> t -> unit
val get_or_init : Signal.scheduler -> t -> t Signal.state
val ready : unit -> bool
val state : unit -> t Signal.state
val value : unit -> t
val signal : unit -> t Signal.signal
val set : (t -> t) -> unit
val bind_journal_format : Lui_ui.ui_context -> Model.t Signal.signal -> unit
val ensure : Lui_ui.ui_context -> unit
val capture_context : unit -> unit -> bool
val poke : unit -> unit
val set_query : string -> unit
val set_tab : string -> unit
val back : unit -> unit
val forward : unit -> unit
val prepare_window : (unit -> unit) ref
val open_window : (string option -> unit) option ref
val navigate_file : [ `Config | `Css ] -> unit
val open_file : ([ `Config | `Css ] -> unit) ref
val open_detached : unit -> bool
val open_at : string -> unit
val clear_pending_tab : unit -> unit
val note_menu_open : unit -> unit
val consume_menu_open_shortcut : unit -> bool
val page_name_lc : string -> string
val activate : unit -> unit
val deactivate : unit -> unit
val config_get : string -> Wire.t option
val config_bool : string -> default:bool -> bool
val map_assoc : string -> 'a -> (Wire.t * 'a) list -> (Wire.t * 'a) list
val map_dissoc : string -> (Wire.t * 'a) list -> (Wire.t * 'a) list
val config_set_bool : string -> bool -> unit
val config_toggle : string -> default:bool -> unit
type home_result = Home_ok | Home_missing | Home_error
val set_home_page : string -> (home_result -> unit) -> unit
val storage_bool : string -> default:bool -> bool
val supports_automatic_backups : unit -> bool
val automatic_backups : unit -> bool
val set_automatic_backups : bool -> unit
val document_mode : unit -> bool
val toggle_document_mode : unit -> unit
val doc_mode_newline : unit -> bool
val toggle_recent : unit -> unit
val set_recent_days : int -> unit
val clear_recent : unit -> unit
val refresh_recent : current:(unit -> bool) -> string list -> unit
val apply_wide_mode : bool -> unit
val set_wide_mode : bool -> unit
val toggle_wide_mode : unit -> unit
val set_shortcut_tooltip : bool -> unit
val developer_mode : unit -> bool
val set_developer_mode : bool -> unit
val plugin_system : unit -> bool
val set_plugin_system : bool -> unit
val plugin_system_boot : unit -> bool
val plugin_restart_required : unit -> bool
val note_quick_capture_failure : Keymap_data.global_hotkey -> unit
val clear_quick_capture_failure : unit -> unit
val quick_capture_failed : unit -> Keymap_data.global_hotkey option
val current_accent : unit -> string
val set_accent : string -> unit
type font_cfg = { ftype : string; fglobal : bool; }
val cjk_font_family : lang:string -> string -> string option
val editor_font_family : ?apple:bool -> string -> string
val current_editor_font : unit -> font_cfg
val application_font_family : apple:bool -> unit -> string
val interface_font_family : apple:bool -> unit -> string
val set_editor_font_type : string -> unit
val set_editor_font_global : bool -> unit
val set_date_format : string -> bool Js.Promise.t
val focus_keymap_search : unit -> unit
