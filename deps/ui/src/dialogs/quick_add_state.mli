type t = { page_uuid : string option; blocks : Model.block list; }
val empty : t
val latest : t ref
val st : t Signal.state option ref
val mount : Lui_ui.ui_context -> t -> unit
val get_or_init : Signal.scheduler -> t -> t Signal.state
val ready : unit -> bool
val state : unit -> t Signal.state
val signal : unit -> t Signal.signal
val standalone : bool ref
val try_lock_editor : (unit -> (unit -> unit) option) option ref
val on_close : (unit -> unit) option ref
val ensure : Lui_ui.ui_context -> unit
val value : unit -> t
val revision : unit -> int
val set : (t -> t) -> unit
val reset : unit -> unit
val drafts : Model.block list -> Model.block list
val refresh : ?current:(unit -> bool) -> unit -> unit Js.Promise.t
