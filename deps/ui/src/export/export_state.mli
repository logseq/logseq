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
module Request : sig
  val default_date_formatter : string
  val date_formatter : string -> string Js.Promise.t
  val content_config_wire : ?extra_config:(Wire.t * Wire.t) list -> string -> Wire.t
  val blocks_args : string -> t -> string -> Wire.t -> Wire.t list
  val edn_args : string -> t -> Wire.t list
  val edn_content : serialize:(Wire.t -> string) -> Wire.t -> (string, string) result
  val export_formatted : ?extra_config:(Wire.t * Wire.t) list -> string -> t -> string Js.Promise.t
  val export_edn : string -> t -> serialize:(Wire.t -> string) -> string Js.Promise.t
end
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
val own_preview : (unit -> unit) -> unit
val dispose_preview : unit -> unit
val current_request : string -> unit -> bool
val regenerate :
  serialize:(Wire.t -> string) ->
  png:(t Signal.state -> current:(unit -> bool) -> unit) ->
  pdf:(t Signal.state -> current:(unit -> bool) -> t -> unit) ->
  t Signal.state -> unit
val save_text : t -> unit
