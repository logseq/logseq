(** Conversion helpers between the native Js.Json compatibility tree and
    Yojson values used by the HTTP/MCP protocol layer. *)

val yojson_of_js : Js.Json.t -> Yojson.Safe.t
val js_of_yojson : Yojson.Safe.t -> Js.Json.t
val js_obj : (string * Js.Json.t) list -> Js.Json.t
val stringify_js : Js.Json.t -> string
val field : string -> Js.Json.t -> Js.Json.t option
val string_field : string -> Js.Json.t -> string option
val error_json : string -> Js.Json.t
