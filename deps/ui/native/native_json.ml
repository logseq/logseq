let rec yojson_of_js (value : Js.Json.t) : Yojson.Safe.t =
  match value with
  | Js.Json.JNull -> `Null
  | Js.Json.JBoolean b -> `Bool b
  | Js.Json.JNumber n ->
      if Float.is_integer n && Float.abs n <= float_of_int max_int then `Int (int_of_float n)
      else `Float n
  | Js.Json.JString s -> `String s
  | Js.Json.JArray items -> `List (Array.to_list items |> List.map yojson_of_js)
  | Js.Json.JObject fields -> `Assoc (List.map (fun (k, v) -> (k, yojson_of_js v)) fields)

let rec js_of_yojson (value : Yojson.Safe.t) : Js.Json.t =
  match value with
  | `Null -> Js.Json.JNull
  | `Bool b -> Js.Json.JBoolean b
  | `Int n -> Js.Json.JNumber (float_of_int n)
  | `Intlit s -> (
      match float_of_string_opt s with
      | Some n -> Js.Json.JNumber n
      | None -> Js.Json.JString s)
  | `Float f -> Js.Json.JNumber f
  | `String s -> Js.Json.JString s
  | `List items -> Js.Json.JArray (Array.of_list (List.map js_of_yojson items))
  | `Assoc fields -> Js.Json.JObject (List.map (fun (k, v) -> (k, js_of_yojson v)) fields)

let js_obj fields = Js.Json.JObject fields

let rec assoc_opt name = function
  | [] -> None
  | (key, value) :: rest -> if String.equal key name then Some value else assoc_opt name rest

let field name = function
  | Js.Json.JObject fields -> assoc_opt name fields
  | _ -> None

let string_field name value =
  match field name value with
  | Some (Js.Json.JString value) -> Some value
  | _ -> None

let error_json message = js_obj [ "error", Js.Json.JString message ]

let stringify_js value = Yojson.Safe.to_string (yojson_of_js value)
