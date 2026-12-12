module Transit = Transit_melange.Transit.Json

type tx_entry =
  { tx : string
  ; tx_id : string option
  ; outliner_op : string option
  }

type batch =
  { t_before : int
  ; txs : tx_entry list
  ; client_revision : string option
  }

type js_date

external make_date : float -> js_date = "Date" [@@mel.new]
external to_iso_string : js_date -> string = "toISOString" [@@mel.send]

let iso_of_milliseconds milliseconds =
  milliseconds |> Int64.to_float |> make_date |> to_iso_string

let rec query_form_of_transit = function
  | Transit.Null -> Datascript.QueryFormNil
  | Transit.Bool value -> QueryFormBool value
  | Transit.Int value -> QueryFormInt (Int64.of_int value)
  | Transit.Int64 value -> QueryFormInt value
  | Transit.Float value -> QueryFormFloat value
  | Transit.String value -> QueryFormString value
  | Transit.Keyword value -> QueryFormKeyword value
  | Transit.Symbol value -> QueryFormSymbol value
  | Transit.Big_int value ->
    (match Int64.of_string_opt value with
     | Some value -> QueryFormInt value
     | None -> invalid_arg ("invalid Transit big integer: " ^ value))
  | Transit.Big_decimal value ->
    (match Float.of_string_opt value with
     | Some value -> QueryFormFloat value
     | None -> invalid_arg ("invalid Transit big decimal: " ^ value))
  | Transit.Date value -> QueryFormTagged ("inst", QueryFormString (iso_of_milliseconds value))
  | Transit.Uuid value -> QueryFormTagged ("uuid", QueryFormString value)
  | Transit.Array values -> QueryFormVector (List.map query_form_of_transit values)
  | Transit.List values -> QueryFormList (List.map query_form_of_transit values)
  | Transit.Set values -> QueryFormSet (List.map query_form_of_transit values)
  | Transit.Map entries ->
    QueryFormMap
      (List.map
         (fun (key, value) -> (query_form_of_transit key, query_form_of_transit value))
         entries)
  | Transit.Tagged (tag, value) -> QueryFormTagged (tag, query_form_of_transit value)
  | Transit.Binary _ | Transit.Uri _ -> invalid_arg "unsupported Transit value in transaction data"

let strip_explicit_tx_metadata form =
  let strip_entry = function
    | Datascript.QueryFormVector
        [ ((Datascript.QueryFormKeyword ("db/add" | "db/retract") | Datascript.QueryFormSymbol ("db/add" | "db/retract")) as op)
        ; entity_ref
        ; attr
        ; value
        ; _
        ] ->
      Datascript.QueryFormVector [ op; entity_ref; attr; value ]
    | Datascript.QueryFormList
        [ ((Datascript.QueryFormKeyword ("db/add" | "db/retract") | Datascript.QueryFormSymbol ("db/add" | "db/retract")) as op)
        ; entity_ref
        ; attr
        ; value
        ; _
        ] ->
      Datascript.QueryFormList [ op; entity_ref; attr; value ]
    | entry -> entry
  in
  match form with
  | Datascript.QueryFormVector entries -> Datascript.QueryFormVector (List.map strip_entry entries)
  | Datascript.QueryFormList entries -> Datascript.QueryFormList (List.map strip_entry entries)
  | _ -> form

let transit_key_name = function
  | Transit.String value | Transit.Keyword value | Transit.Symbol value -> Some value
  | _ -> None

let rec collect_map_orders acc value =
  match value with
  | Transit.Map entries ->
    let names = List.map (fun (key, _) -> transit_key_name key) entries in
    let acc =
      if List.exists Option.is_none names then acc
      else
        let names = List.filter_map (fun value -> value) names in
        let signature = List.sort_uniq compare names in
        if List.length signature <> List.length names || List.exists (fun (known, _) -> known = signature) acc then acc
        else acc @ [ signature, names ]
    in
    List.fold_left (fun acc (key, value) -> collect_map_orders (collect_map_orders acc key) value) acc entries
  | Transit.Array values | Transit.List values | Transit.Set values ->
    List.fold_left collect_map_orders acc values
  | Transit.Tagged (_, value) -> collect_map_orders acc value
  | Transit.Null | Transit.Bool _ | Transit.Int _ | Transit.Int64 _ | Transit.Float _ | Transit.String _
  | Transit.Keyword _ | Transit.Symbol _ | Transit.Big_int _ | Transit.Big_decimal _ | Transit.Date _
  | Transit.Uuid _ | Transit.Binary _ | Transit.Uri _ -> acc

let map_orders_of_transit text =
  try collect_map_orders [] (Transit.of_string text) with _ -> []

let tx_ops_of_transit text =
  text
  |> Transit.of_string
  |> query_form_of_transit
  |> strip_explicit_tx_metadata
  |> Datascript.Data_readers.tx_data_of_edn_form

let json_field object_ key = Js.Dict.get object_ key

let string_field object_ key =
  match json_field object_ key with
  | Some value -> Js.Json.decodeString value
  | None -> None

let number_field object_ key =
  match json_field object_ key with
  | Some value -> Js.Json.decodeNumber value
  | None -> None

(* upstream coerces tx-id through the malli :uuid schema, so only the
   canonical dashed hex form passes validation; anything else makes the
   whole batch a 400 invalid tx *)
let is_uuid_format value =
  let hex c =
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  in
  let check index =
    let c = value.[index] in
    if index = 8 || index = 13 || index = 18 || index = 23 then c = '-' else hex c
  in
  String.length value = 36 && List.for_all check (List.init 36 (fun i -> i))

let tx_entry_of_json value =
  match Js.Json.decodeObject value with
  | None -> None
  | Some object_ ->
    (match string_field object_ "tx" with
     | None -> None
     | Some tx ->
       (match string_field object_ "tx-id" with
        | Some tx_id when not (is_uuid_format tx_id) -> None
        | tx_id ->
          Some
            { tx
            ; tx_id
            ; outliner_op = string_field object_ "outliner-op"
            }))

let batch_of_json body =
  match Js.Json.decodeObject body with
  | None -> None
  | Some object_ ->
    (match number_field object_ "t-before", json_field object_ "txs" with
     | Some t_before, Some txs_json ->
       (match Js.Json.decodeArray txs_json with
        | Some tx_values ->
          let txs = tx_values |> Array.to_list |> List.map tx_entry_of_json in
          if List.exists Option.is_none txs then None
          else
            Some
              { t_before = int_of_float t_before
              ; txs = List.filter_map (fun value -> value) txs
              ; client_revision = string_field object_ "client-revision"
              }
        | None -> None)
     | _ -> None)

let parse_batch text =
  try batch_of_json (Js.Json.parseExn text) with _ -> None

let json_string_field text key =
  try
    match Js.Json.decodeObject (Js.Json.parseExn text) with
    | Some object_ -> string_field object_ key
    | None -> None
  with _ -> None

let json_number_field text key =
  try
    match Js.Json.decodeObject (Js.Json.parseExn text) with
    | Some object_ ->
      (match number_field object_ key with
       | Some value -> Some (int_of_float value)
       | None -> None)
    | None -> None
  with _ -> None
