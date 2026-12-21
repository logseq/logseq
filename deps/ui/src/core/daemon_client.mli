val open_graph_folder : 'a -> unit
external getf : Js.Json.t -> string -> Js.Json.t = "" [@@mel.get_index]
external json_stringify : Js.Json.t -> string = "stringify"
  [@@mel.scope "JSON"]
val is_electron : unit -> bool
val jobj : (string * Js.Json.t) list -> Js.Json.t
