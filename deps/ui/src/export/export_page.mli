module S = Export_state
val png_export_supported : bool
val set_png_transparent : S.t Signal.state -> unit
val pdf_export_supported : bool
val regen : S.t Signal.state -> unit
val set_fmt : S.t Signal.state -> S.fmt -> unit
val opt_change : S.t Signal.state -> (S.t -> S.t) -> unit
external clipboard_write : string -> unit Js.Promise.t
  = "navigator.clipboard.writeText"
val clipboard_config : string -> (Wire.t * Wire.t) list
val copy : S.t Signal.state -> unit
val copy_png : S.t Signal.state -> unit
val save_to_file : S.t Signal.state -> unit
