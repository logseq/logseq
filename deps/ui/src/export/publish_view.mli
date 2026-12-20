module W = Wire
type pst = {
  page_uuid : string option;
  page_db_id : int option;
  password : string;
  visible : bool;
  publishing : bool;
  committed : bool;
  password_error : bool;
  instance : unit ref;
}
val mount : Lui_ui.ui_context -> pst -> unit
val get_or_init : Signal.scheduler -> pst -> pst Signal.state
val ready : unit -> bool
val state : unit -> pst Signal.state
val value : unit -> pst
val signal : unit -> pst Signal.signal
val set : (pst -> pst) -> unit
val open_dialog : string -> int option -> unit
val published_url_ident : string
val unpublish : page_uuid:string -> String.t -> unit
val body : Model.t Signal.signal -> Lui_elements.t
val upload_page_assets : repo:string -> base:string -> token:string option -> graph_uuid:string -> ?is_cancelled:(unit -> bool) -> W.t -> W.t Js.Promise.t
val unpublish_endpoint : base:string -> graph_uuid:string -> local_graph_uuid:string option -> page_uuid:string -> string -> string option
