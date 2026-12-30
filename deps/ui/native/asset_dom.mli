module S = Editor_state
module W = Wire
type prepared_asset = {
  size : int;
  checksum : string;
  stage : unit -> bool Js.Promise.t;
  write : name:string -> unit Js.Promise.t;
  repair : name:string -> bool Js.Promise.t;
  release : unit -> unit;
}
val prepare_path_asset :
  repo:string ->
  (unit -> In_channel.t option) -> prepared_asset option Js.Promise.t
val open_regular_file : string -> Unix.file_descr option
val install_upload_file_opener : (string -> Unix.file_descr option) -> unit
val upload_files :
  ?upload:Editor_actions.asset_upload -> Js.Json.t array -> unit
val pick_files : unit -> unit
val show_asset_in_folder : string -> unit
val pick_property_files : multiple:bool -> Editor_actions.asset_upload -> unit
type pending_asset = { file : string; listeners : (unit -> unit) list; }
val on_asset_write_finish : repo':string -> asset_id:string -> unit
val retry_pending : unit -> unit
val is_image : string -> bool
type asset_measurement = {
  measure_node : int;
  measure_uuid : string;
  measure_url : string;
}
val macos_webview_media : is_video:bool -> string -> bool
val local_webm_path : string -> string option
val local_mp4_path : string -> string option
val macos_webview_audio : http_webm_audio:bool -> string -> bool
val notify_local_media_failure : int -> string -> unit
val activate_video_fallback : int -> string -> bool
type video_volume_action =
    [ `Adjust of float | `Read | `Set of float | `Toggle ]
val notify_webkit_video_mute : int -> string -> bool -> unit
val video_extension : string -> bool
val is_media : string -> bool
val whiteboard_plugin_lookup : (string -> string option) ref
val whiteboard_plugin : string -> string option
val preview_dimensions : Model.block -> (int * int) option
module Media_bar :
  sig
    val height : int
    val play_inset : int
    val play_button_padding : int
    val seek_gap : int
    val mute_reserve : int
    val fullscreen_reserve : int
    val speed_reserve : int
    val end_inset : int
    val clock_width : int
    val min_seek_width : int
    val controls_gap : int
    val volume_slider_width : int
    val volume_reserve : int
    val controls_row :
      Lui_elements.t list -> [< `general | `tree_item ] Lui_elements.el
    val volume_fits : has_speed:bool -> int -> bool
  end
val plugin_media_element :
  is_video:bool -> source:string -> width:int -> height:int -> Lui_elements.t
val preview_images : Wire.t list -> unit
val apply_lightbox_zoom_anchor : unit -> unit
val pinch_lightbox :
  capture_anchor:(unit -> (unit -> unit) option) ->
  phase:[ `Begin | `Update | `End ] -> scale:float -> bool
val zoom_lightbox_by_wheel :
  momentum:bool ->
  capture_anchor:(unit -> (unit -> unit) option) -> float -> bool
val open_image_lightbox :
  numbering:[< `Document_order | `From_clicked ] ->
  selector:string ->
  clicked:int option -> source:string -> alt:string -> unit
val open_table_file : uuid:string -> ext:string -> label:string -> shift:bool -> new_window:bool -> W.t -> unit
val gallery_cover :
  ?captioned:bool -> ?preview_image:bool -> width:int -> height:int -> W.t -> Lui_elements.t
val image_png : (int -> (unit -> string) option) ref
val block_view : string -> Model.block -> Lui_elements.t
val content_view : string -> Model.block -> Lui_elements.t
val install : unit -> unit
val delete_asset : String.t -> unit
val local_media_source : string -> bool
val cleartext_macos_audio : string -> bool
val video_uses_webview : string -> bool
val video_fullscreen_surface : string
val audio_uses_webview : http_webm_audio:bool -> string -> bool
val windows_media_path : string -> string option
val local_desktop_media_source : string -> bool
val on_native_media_control : (int -> [ `Toggle | `Navigate of Lui_elements.navigation ] -> unit) ref
val on_native_media_mute : (webkit:bool -> int -> string -> [ `Read | `Toggle ] -> (bool -> unit) -> unit) ref
val on_native_video_rate : (int -> string -> [ `Read | `Set of float ] -> float option) ref
val on_native_video_volume : (int -> string -> video_volume_action -> (float * bool) option) ref
val local_media_failed : (int -> string -> bool) ref
val display_clipboard_path : string -> string
val confirm_clipboard_paths : upload:Editor_actions.asset_upload -> prepare:(repo:string -> string -> prepared_asset option Js.Promise.t) -> string list -> unit
val lightbox_scroll_id : string
val lightbox_zoomed_image_id : string
val lightbox_image_id : string
val close_video_fullscreen : unit -> unit
val media_playback_source : string -> string

val upload_png : upload:Editor_actions.asset_upload -> string -> unit
