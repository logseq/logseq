type confirm_checkbox = {
  cc_id : string;
  cc_label : string;
  cc_checked : bool Signal.state;
}
type confirm = {
  title : string;
  desc : string;
  warning : string option;
  details : string;
  destructive : bool;
  autofocus_confirm : bool;
  confirm_label : string;
  cancel_label : string;
  checkbox : confirm_checkbox option;
  custom_content : (unit -> Lui_elements.t) option;
  on_confirm : unit -> unit;
}
type file_graph_options =
  { extract_code : bool Signal.state
  ; all_tags : bool Signal.state
  ; tags : string Signal.state
  ; remove_tags : bool Signal.state
  ; properties : string Signal.state
  ; parents : string Signal.state
  }

type prompt_preview =
  { heading : string
  ; summary : string
  ; details : string
  ; logo : string option
  ; change_file : (string -> unit) option
  ; file_graph : file_graph_options option
  }

type prompt = {
  title : string;
  preview : prompt_preview option;
  desc : string;
  multiline : bool;
  secure : bool;
  placeholder : string;
  default_value : string;
  submit_label : string;
  on_submit : string -> unit;
  on_dismiss : unit -> unit;
}
type pdf_asset_form = {
  title : string;
  source : string;
  pick_source : (string -> unit) -> unit;
  create :
    current:(unit -> bool) ->
    title:string ->
    source:string -> (string option, string) result Js.Promise.t;
  on_created : string -> unit;
}
type ui_request = {
  ur_id : string;
  ur_reason : string;
  ur_reject : unit -> unit;
}
type docinfo = { di_rows : (string * string) list; di_text : string; }
type tag = { uuid : string; db_id : int; title : string; }
type layer =
    Named of string
  | Confirm
  | Prompt
  | Pdf_asset
  | Ui_request
  | Docinfo
  | Tag
type t = {
  order : layer list;
  dialogs : string list;
  confirm : confirm option;
  prompt : prompt option;
  pdf_asset : pdf_asset_form option;
  ui_request : ui_request option;
  docinfo : docinfo option;
  tag : tag option;
}
type focus_return = {
  return_element : Ui_services.el option;
  return_editing : Editor_state.editing option;
  return_selection : Editor_state.selection_snapshot option;
  return_context : string * Model.route;
}
val initial : t
val st : t Signal.state option ref
val mount : Lui_ui.ui_context -> t -> unit
val get_or_init : Signal.scheduler -> t -> t Signal.state
val ready : unit -> bool
val state : unit -> t Signal.state
val value : unit -> t
val signal : unit -> t Signal.signal
val ensure : Lui_ui.ui_context -> unit
val has_layer : t -> bool
val set : ?dismiss:bool -> (t -> t) -> unit
val is_open : string -> bool
val is_top : string -> bool
val open_ : string -> unit
val close_prompt : unit -> unit
val dismiss_prompt : unit -> unit
val close_top : unit -> unit
val open_ui_request : ui_request -> unit
val clear_ui_request : unit -> unit
val expire_ui_request : string -> unit
val close_named : string -> unit
val update_return_selection :
  layer -> (Editor_state.selection_snapshot -> Editor_state.selection_snapshot option) -> unit
val close_all : unit -> unit
val ask :
  title:string ->
  desc:string ->
  ?warning:string ->
  ?details:string ->
  destructive:bool ->
  ?autofocus_confirm:bool ->
  ?confirm_label:string ->
  ?cancel_label:string ->
  ?checkbox:confirm_checkbox ->
  ?custom_content:(unit -> Lui_elements.t) ->
  on_confirm:(unit -> unit) -> unit -> unit
val close_confirm : unit -> unit
val confirm : unit -> unit
val prompt :
  title:string ->
  ?preview:prompt_preview ->
  ?desc:string ->
  ?multiline:bool ->
  ?secure:bool ->
  ?placeholder:string ->
  ?default_value:string ->
  ?submit_label:string ->
  ?on_dismiss:(unit -> unit) -> on_submit:(string -> unit) -> unit -> unit
val submit_prompt : string -> unit
val open_pdf_asset : pdf_asset_form -> unit
val close_pdf_asset : unit -> unit
val open_docinfo : docinfo -> unit
val close_docinfo : unit -> unit
val open_tag : uuid:string -> db_id:int -> title:string -> unit
val close_tag : unit -> unit
val known : string -> bool
val init : unit -> unit
val focus_returns : (layer * focus_return) list ref
val capture_focus_return : unit -> (unit -> bool)
val set_editing_restore_hook : (Editor_state.editing -> unit) -> unit
val set_selection_restore_hook : (Editor_state.selection_snapshot -> unit) -> unit
val set_editing_exit_hook : (Editor_state.editing -> (unit -> unit) -> unit) -> unit
