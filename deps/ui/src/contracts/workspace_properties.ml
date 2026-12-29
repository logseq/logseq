(* The workspace SDK projects keyword-keyed graph properties only. Epoch
   milliseconds use Int64 on both runtimes, never a Melange int. *)
let rec encode = function
  | Wire.Map entries -> Json.Object (List.map (function
      | (Wire.Keyword key | String key), value -> key, encode value
      | _ -> invalid_arg "Expected a property name") entries)
  | Wire.Keyword name -> Json.Object ["$keyword", String name]
  | Wire.Int n -> Json.Number (float n)
  | Wire.Int64 n | Wire.Date_ms n -> Json.Number (Int64.to_float n)
  | Wire.Float f -> Json.Number f
  | Wire.String s -> Json.String s
  | Wire.Bool b -> Json.Bool b
  | Wire.Nil -> Json.Null
  | _ -> invalid_arg "Unsupported workspace property"

let rec decode = function
  | Json.Object ["$keyword", String name] -> Wire.Keyword name
  | Object entries -> Wire.Map (List.map (fun (key, value) -> Wire.kw key, decode value) entries)
  | Number n when Float.is_integer n && Float.abs n <= 9007199254740991. ->
      Wire.Int64 (Int64.of_float n)
  | Number n -> Wire.Float n
  | String s -> Wire.String s
  | Bool b -> Wire.Bool b
  | Null -> Wire.Nil
  | Array _ -> invalid_arg "Unsupported workspace property"
