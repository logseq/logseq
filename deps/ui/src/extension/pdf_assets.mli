module W = Wire
module D = Web_dom
val in_repo_assets_full_filename : string -> string
val open_pdf_file :
  original_path:string -> href:string -> b:Model.block -> unit
val open_pdf_link : original_path:string -> href:string -> unit
val open_pdf_path : string -> unit
val sc_rect_wire : Model.hl_rect -> W.t
val area_highlight : Model.hl -> bool
val entity_prop_dbid : W.t -> string -> int option
val load_hls_data :
  Model.pdf_asset -> (Model.hl list * int option * string) Js.Promise.t
val del_ref_block : Model.hl -> unit
val inflate_asset :
  original_path:string ->
  href:string ->
  block_uuid:string option ->
  block_db_id:int option ->
  block_external_url:string option -> Model.pdf_asset option
val ensure_ref_block : Model.pdf_asset -> Model.hl -> unit Js.Promise.t
val update_hl_block : Model.hl -> unit
val goto_asset_block : string -> unit
val hl_list_image_src : hl_id:string -> string option Js.Promise.t
val copy_hl_ref : Model.hl -> unit
val goto_block_ref : Model.hl -> unit
val goto_annotations_page : ?id:string -> Model.pdf_asset -> unit
val open_block_ref : Model.block -> unit
val open_block_ref_in_new_window : (Model.block -> unit) option
val hl_image_block : Model.block -> (string option * int option) Js.Promise.t
val persist_hl_area_image :
  viewer:Pdf_state.viewer ->
  new_hl:Model.hl -> region:Model.hl_rect -> int64 option Js.Promise.t
