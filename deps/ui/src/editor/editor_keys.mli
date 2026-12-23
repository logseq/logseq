module S = Editor_state
module A = Editor_actions
val block_edit_exclusions_except_links : string
val block_edit_exclusions : string
val ( let* ) : 'a Js.Promise.t -> ('a -> 'b Js.Promise.t) -> 'b Js.Promise.t
val control_target : Ui_services.ev -> bool
val insert_autopair : Edit_model.t -> string -> Edit_model.t
val link_at_caret :
  string -> int -> [> `Page of string | `Url of string ] option
type vertical_outcome =
    Vertical_inside
  | Vertical_noop
  | Vertical_navigate of string
  | Vertical_title of string
val modified_tab_chord : shift:bool -> bool
val cancel_pending_chord : unit -> unit
val stroke_of : Ui_services.ev -> string option
val page_menu_navigated : unit -> bool
val page_menu_items : string -> Ui_services.el list
val page_menu_key : Ui_services.ev -> bool
val on_global_key : Ui_services.ev -> unit
val on_normal_key : Ui_services.ev -> unit
type vertical_phase =
    Vmeasuring
  | Vnoop
  | Vnavigate of string
  | Vtitle of string
  | Vdraining
type vertical_retry = {
  vr_uuid : string;
  vr_scope : string;
  vr_epoch : int ref;
  vr_event : Edit_input.event;
  vr_caret : int;
  vr_queue : Edit_input.event Queue.t;
  mutable vr_active : bool;
  mutable vr_phase : vertical_phase;
  mutable vr_text_expected : int;
  mutable vr_title_target : string option;
}
val pending_vertical : vertical_retry option ref
val quick_add_key_event : Edit_model.key_event -> bool
val normalize_nonmac_key : Edit_model.key_event -> Edit_model.key_event
val start_vertical :
  A.S.String_set.elt -> string -> int ref -> Edit_input.event -> int -> unit
val apply_input :
  ?frame:Edit_view.frame Signal.state ->
  ?vertical_retry:bool -> A.S.String_set.elt -> Edit_input.event -> unit
val dispatch_command : string -> unit
val last_block_mousedown : (string * float * string) ref
val drag_cancel : unit -> unit
val drag_reset : unit -> unit
val arm_drag : Ui_services.ev -> unit
val on_native_pointermove : Ui_services.ev -> unit
val on_native_node_rect : unit -> unit
val on_native_pointerup : Ui_services.ev -> unit
val on_keydown : Ui_services.ev -> unit
val selection_clipboard_target : Ui_services.el option -> bool
val on_paste : Ui_services.ev -> unit
val on_click : Ui_services.ev -> unit
val on_editor_insert : Ui_services.ev -> unit
val on_mousedown : Ui_services.ev -> unit
val on_file_dragover : Ui_services.ev -> unit
val install_once : unit -> unit
val cancel_pending_vertical : unit -> unit
val move_block_chord : key:string -> shift:bool -> alt:bool -> meta:bool -> ctrl:bool -> bool
val readonly_block_target : Ui_services.el option -> bool
val edit_key : route:Edit_input.route -> conduit:Edit_input.conduit -> repeat:bool -> ?vertical_outcome:vertical_outcome ref -> string -> Edit_model.key_event -> Edit_model.t -> Edit_model.t
val chord_seq : string list ref
val chord_ms : float ref
val chord_window_ms : float
