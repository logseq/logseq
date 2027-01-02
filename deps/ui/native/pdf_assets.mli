module W = Wire
val current_asset_signal :
  Lui_ui.ui_context -> Model.pdf_asset option Signal.signal
val publish_current_asset : Model.pdf_asset option -> unit
val inflate :
  uuid:string option ->
  db_id:int option ->
  external_url:string option -> path:string -> Model.pdf_asset
val external_pdf_path : string -> string option
val open_pdf_path : string -> unit
val matches_web_pdf : string -> string -> bool
val asset_path :
  repo:string ->
  uuid:string -> ext:string -> external_url:string option -> string
val open_pdf_file : shift:bool -> uuid:string -> ext:string -> b:Model.block -> unit
val open_inline_pdf : src:string -> unit
val open_inline_pdf_in_new_window : src:string -> unit
val request_popout :
  uuid:string -> ?dbid:int -> ?page:int -> ?highlight:string ->
  ?external_url:string -> ?path:string -> unit -> unit
val open_pdf_file_in_new_window :
  uuid:string -> ext:string -> b:Model.block -> unit
val area_highlight : Model.hl -> bool
type write_context = {
  model : Model.t;
  repo : string;
  history : W.t;
  runtime_url : string;
  current : unit -> bool;
  journal_day : int;
  journal_title : string;
}
val capture_write_context :
  ?current:(unit -> bool) -> unit -> write_context Js.Promise.t
val register_external_pdf :
  context:write_context ->
  source:string -> title:string -> string option Js.Promise.t
val entity_dbid : W.t -> int option
val entity_prop_dbid : W.t -> string -> int option
val load_hls_data :
  Model.pdf_asset -> (Model.hl list * int option * string) Js.Promise.t
val ensure_ref_block :
  ?context:write_context -> Model.pdf_asset -> Model.hl -> unit Js.Promise.t
val update_hl_block_for : write_context -> Model.hl -> unit Js.Promise.t
val update_hl_block : Model.hl -> unit
val del_ref_block : Model.hl -> unit Js.Promise.t
val copy_hl_ref_for :
  write_context -> Model.pdf_asset -> Model.hl -> unit Js.Promise.t
val copy_hl_ref : Model.hl -> unit
val goto_block_ref_for :
  ?close_after:bool ->
  write_context -> Model.pdf_asset -> Model.hl -> unit Js.Promise.t
val goto_block_ref : Model.hl -> unit
val goto_annotations_page : ?id:string -> Model.pdf_asset -> unit
val open_annotation : new_window:bool -> Model.block -> unit
val open_block_ref : Model.block -> unit
val open_block_ref_in_new_window : (Model.block -> unit) option
val goto_asset_block : string -> unit
val save_area_png : context:write_context -> Bytes.t -> int Js.Promise.t
val hl_image_path : int64 -> string option Js.Promise.t
val windows_drive_file_path : string -> bool
val windows_zotero_share_path : string -> string option
val inline_pdf_reference : windows:bool -> string -> [> `Graph_asset of string | `Local_file of Uri.t | `Unsupported ]
val current_asset_state : Model.pdf_asset option Signal.state option ref
