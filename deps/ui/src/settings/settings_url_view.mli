module T = I18n
val default_publish_base : string
val get_url : string -> string option
val valid_publish_url : string -> bool
val url_editor_body :
  key:string ->
  storage_key:string ->
  title:string ->
  desc:string ->
  placeholder:string ->
  saved_msg:string ->
  cleared_msg:string ->
  reset_label:string ->
  ?validate:(string -> bool) ->
  ?invalid_error:string ->
  ?prepare:(string option -> unit Js.Promise.t) ->
  on_saved:(unit -> unit) -> Model.t Signal.signal -> Lui_elements.t
val sync_title : unit -> string
val publish_title : unit -> string
val sync_body : Model.t Signal.signal -> Lui_elements.t
val publish_body : Model.t Signal.signal -> Lui_elements.t
