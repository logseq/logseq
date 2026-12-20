val identifier : string
val web_profile : Lui_protocol.platform_profile
val register : Lui_extension.extension_registry -> unit
type caret_rect_reply = { cx : int; cy : int; ch : int; ox : int; oy : int; }
val note_measurement : string -> Js.Json.t -> unit
val conduit : string -> Edit_input.conduit option
val invalidate : string -> unit
