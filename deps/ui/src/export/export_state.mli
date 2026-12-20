type fmt = Text | Opml | Html | Png | Pdf | Edn
type pdf_status = Pdf_idle | Pdf_loading | Pdf_ready | Pdf_error
type t = {
  page_uuid : string option;
  page_db_id : int option;
  block_uuids : string list;
  has_top_level : bool;
  fmt : fmt;
  content : string option;
  copied : bool;
  indent_style : string;
  remove_options : string list;
  newline_after_block : bool;
  open_blocks_only : bool;
  level_lte : int option;
  png : Webapi.Blob.t option;
  png_url : string option;
  png_transparent : bool;
  png_ready : bool;
  png_bytes : string option;
  pdf_bytes : string option;
  pdf_status : pdf_status;
  pdf_preview_url : string option;
}
val defaults : unit -> t
val persist : t -> unit
type pending_target =
    Pending_page of string * int option * bool
  | Pending_blocks of string list
val arm : string -> int option -> has_top_level:bool -> unit
val arm_blocks : string list -> unit
val mount : Lui_ui.ui_context -> t -> unit
val get_or_init : Signal.scheduler -> t -> t Signal.state
val ready : unit -> bool
val state : unit -> t Signal.state
val value : unit -> t
val signal : unit -> t Signal.signal
val set : (t -> t) -> unit
val st : Lui_ui.ui_context -> t Signal.state
val cur : t Signal.state -> t
val mutate : t Signal.state -> (t -> t) -> unit
val open_ : Lui_ui.ui_context -> unit
