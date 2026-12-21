type editor_options =
  { line_wrapping : bool
  ; line_numbers : bool
  ; read_only : bool
  ; auto_close_brackets : bool
  ; match_brackets : bool
  ; style_active_line : bool
  ; tab_size : int
  ; indent_unit : int
  }

val normalize_lang : string -> string
val configured_line_wrapping_in_model : Model.t -> lang:string -> bool
val effective_options :
  line_wrap_override:bool option ->
  lang:string ->
  surface_read_only:bool ->
  ignore_user_read_only:bool ->
  editor_options
val canonical_line_wrap_override : lang:string -> bool -> bool option
