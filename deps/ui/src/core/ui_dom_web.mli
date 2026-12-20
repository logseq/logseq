external files_js : Js.Json.t -> Js.Json.t array = "files" [@@mel.get]
val truncate_old_versions_js : Js.Json.t -> unit Js.Promise.t
val decode_u8_js : Js.Typed_array.Uint8Array.t -> string Js.Promise.t
type element_index
val json_of_js : Js.Json.t -> Json.t
val el_of : Js.Json.t -> Ui_services.el
val ev_of : Js.Json.t -> Ui_services.ev
val ops : Ui_services.dom
val timers : Ui_services.timers
val files : Ui_services.files
