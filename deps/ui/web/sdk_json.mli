external json_obj : 'a Js.Dict.t -> Js.Json.t = "%identity"
val json_arr : Js.Json.t array -> Js.Json.t
val to_js : Json.t -> Js.Json.t
val of_js : Js.Json.t -> Json.t
