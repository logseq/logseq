module P = Lui_protocol
module I = I18n
module S = Properties_state
type choice = Emoji of string | Tabler of (string * string option) | Remove
type tab = Tab_all | Tab_emoji | Tab_icon
val icon_el :
  ?key:string -> ?size:float -> ?cls:string -> Node_icon.t -> Lui_elements.t
val page_icon_el : ?size:float -> Model.page -> Lui_elements.t
val icon_id : string -> string
val remember_emoji : string -> unit
val suggested_emoji_ids : unit -> string list
type item = Emoji_item of string * string | Tabler_item of string * string
type pstate = {
  q : string;
  tab : tab;
  emoji_results : (string * string) list;
  reset : int;
  pal_open : bool;
  cat_open : bool;
  preset : string option;
}
val picker_width : int
val picker_view :
  del:bool ->
  emoji_only:bool ->
  on_chosen:(choice -> unit) -> close:(unit -> unit) -> Lui_elements.t
type picker_opts = { emoji_only : bool; sub : bool; }
val open_picker_with_opts :
  anchor:Ui_services.el ->
  del:bool ->
  opts:picker_opts -> on_chosen:(choice -> unit) -> string
val open_picker :
  anchor:Ui_services.el -> del:bool -> on_chosen:(choice -> unit) -> unit
