module S = Editor_state
module W = Wire
module B = Web_dom
module A = Asset_store
type lightbox
val on_asset_write_finish : repo':string -> asset_id:string -> unit
val retry_pending : unit -> unit
val asset_url_sigs : (string, string Signal.state) Hashtbl.t
val block_view : String.t -> Model.block -> Lui_elements.t
val open_table_file : uuid:string -> ext:string -> label:string -> new_window:bool -> W.t -> unit
val gallery_cover :
  ?captioned:bool -> ?preview_image:bool -> width:int -> height:int -> W.t -> Lui_elements.t
val install : unit -> unit
val pick_files : unit -> unit
val pick_property_files : multiple:bool -> Editor_actions.asset_upload -> unit
val preview_images : Js.Json.t array -> unit
val is_image : string -> bool
val video_extension : string -> bool
val is_media : string -> bool
val preview_dimensions : Model.block -> (int * int) option
val plugin_media_element :
  is_video:bool ->
  source:string -> width:int -> height:int -> Lui_elements.t
val content_view : ?captioned:bool -> string -> Model.block -> Lui_elements.t
val whiteboard_plugin : string -> string option
val whiteboard_plugin_lookup : (string -> string option) ref
val upload_files :
  ?upload:Editor_actions.asset_upload ->
  ?drop_target:string -> Js.Json.t array -> unit
val external_http_media_url : string -> string option
val drag_width :
  centered:bool -> side:[ `Left | `Right ] -> start_x:float -> x:float -> start_w:float -> float
val align_op : string -> string -> W.t
val alignment_menu_items : string -> string option -> Views_popup.menu_item list
val ready_for : string -> string -> Lui_ui.ui_context -> bool Signal.state
val asset_container : string -> Model.block -> Lui_elements.t
val ready_sigs : (string, string * string * bool Signal.state) Hashtbl.t
