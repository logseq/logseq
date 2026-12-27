type deck = { deck_eid : int; deck_uuid : string; deck_label : string; }
type status = Closed | Opening | Loading | Ready | Failed

type t = {
  status : status Signal.state;
  decks : deck list Signal.state;
  sel : int Signal.state;
  selected_deck_eid : int option ref;
  opts_open : bool Signal.state;
  cards : int array Signal.state;
  has_cards : bool Signal.state;
  pos : int Signal.state;
  phase : string Signal.state;
  cur : Model.block option Signal.state;
  crumbs : (string * string) list Signal.state;
  due_labels : string list Signal.state;
  info_open : bool Signal.state;
  grading : bool Signal.state;
  session : int ref;
}
val st_ref : t option ref
val create : Signal.scheduler -> t
val cards_class_uuid : string -> string option Js.Promise.t
val refs_to_names : string -> (string * string) list -> string
val card_at : int array -> int -> int option
val reload : t -> unit
val rate : t -> string -> unit
val toggle_opts : t -> unit
val close_opts : t -> unit
val toggle_info : t -> unit
val close_info : t -> unit
val select_deck : t -> int -> unit
val practice_again : t -> unit
val close : t -> unit
val add_cards_block : t -> unit
module Due_count :
  sig
    val st : int Signal.state option ref
    val mount : Lui_ui.ui_context -> int -> unit
    val get_or_init : Signal.scheduler -> int -> int Signal.state
    val ready : unit -> bool
    val state : unit -> int Signal.state
    val value : unit -> int
    val signal : unit -> int Signal.signal
    val set : (int -> int) -> unit
  end
val update_due_count : unit -> unit
val start_review : t -> int option -> unit
val start_all_cards : t -> unit
val open_cards : int option -> unit
val has_cloze : string -> bool
val descriptor : unit -> Workspace_sdk.Pane.descriptor
type review = { next: string; children: bool; reveal: bool;
                prompt: string option; actions: string list }
val review_view : bool -> string -> review
val ratings : unit -> Workspace_sdk.Pane.action list
val next_phase : bool -> string -> string
val advance_phase : t -> unit
val install_modal_listeners : scope:Signal.scope -> t -> unit
val on_keydown : ?escape_close:bool -> Ui_services.ev -> t -> unit
val init : Model.t Signal.signal -> t
val ensure : Model.t Signal.signal -> unit
