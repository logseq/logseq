val identifier : string

val register : Lui_extension.extension_registry -> unit

(** Mount the terminal leaf.  The integer is the layout leaf id and the
    string is the coordinator-owned opaque session id. *)
val view : int -> string -> Lui_elements.t

(** Close sessions absent from the coordinator-supplied live id list. *)
val reconcile : string list -> unit

val shutdown : unit -> unit

(** Attach an explicit host-provided argv without invoking a shell. *)
val attach : string -> string array -> unit

(** Start a session once, independently of the lifetime of its UI node. *)
val start : string -> unit
val running : string -> bool

(** Host-facing session operations.  All ids are the opaque session ids;
    unknown ids are ignored because unmount and input can race. *)
val pump_all : unit -> string list
val frame : string -> Ghostty.frame option
val apply_theme : string -> int -> (Ghostty.t -> unit) -> unit
val input_key : string -> Lui_window.Input.key -> Lui_window.Input.mods -> unit
val mouse_tracking : string -> shift:bool -> bool
val input_mouse :
  string -> Ghostty.mouse_action -> Ghostty.mouse_button -> Lui_window.Input.mods -> int * int -> unit
val input_text : string -> string -> unit
val paste : string -> string -> unit

(** Clipboard access belongs to the host platform. The native host installs
    these operations once at startup; without installation clipboard actions
    are inert rather than bound to a platform-specific shell backend. *)
val set_clipboard_io : read:(unit -> string option) -> write:(string -> bool) -> unit
val paste_clipboard : string -> unit
val copy_to_clipboard : string -> unit

val focus : string -> bool -> unit
val scroll_rows : string -> int -> unit
val scroll_bottom : string -> unit
val resize : string -> cols:int -> rows:int -> cell_width:int -> cell_height:int -> unit

val select : string -> Ghostty.selection -> unit
val selected : string -> Ghostty.point -> bool
val selection_text : string -> string option
