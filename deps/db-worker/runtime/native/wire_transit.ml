module T = Transit_core.Json

let rec to_transit (t : Wire.t) : T.value =
  match t with
  | Wire.Nil -> T.Null
  | Wire.Bool b -> T.Bool b
  | Wire.String s -> T.String s
  | Wire.Int n -> T.Int n
  | Wire.Int64 n -> T.Int64 n
  | Wire.Float f -> T.Float f
  | Wire.Binary s -> T.Binary s
  | Wire.Keyword s -> T.Keyword s
  | Wire.Symbol s -> T.Symbol s
  | Wire.Big_decimal s -> T.Big_decimal s
  | Wire.Big_int s -> T.Big_int s
  | Wire.Date_ms ms -> T.Date ms
  | Wire.Uuid s -> T.Uuid s
  | Wire.Uri s -> T.Uri s
  | Wire.Array xs -> T.Array (List.map to_transit xs)
  | Wire.List xs -> T.List (List.map to_transit xs)
  | Wire.Map kvs -> T.Map (List.map (fun (k, v) -> (to_transit k, to_transit v)) kvs)
  | Wire.Set xs -> T.Set (List.map to_transit xs)
  | Wire.Tagged (tag, rep) -> T.Tagged (tag, to_transit rep)

let write_json_string buffer text = Yojson.Safe.to_buffer buffer (`String text)

let write_serializable_db ~transit_of_schema ~transit_of_datom
    (db : Datascript.serializable_db) : string =
  let context = Transit_json.make_write_context Transit_json.Normal in
  let buffer = Buffer.create 65_536 in
  let write_value wire =
    Yojson.Safe.to_buffer buffer
      (Transit_json.yojson_of_value context (to_transit wire))
  in
  let write_key wire =
    match Transit_json.key_string context (to_transit wire) with
    | Some key -> write_json_string buffer key
    | None -> invalid_arg "write_serializable_db: composite map key"
  in
  Buffer.add_char buffer '[';
  write_json_string buffer (Transit_json.write_cache_any context "~#datascript/DB");
  Buffer.add_char buffer ',';
  Buffer.add_string buffer "[\"^ \"";
  Buffer.add_char buffer ',';
  write_key (Wire.Keyword "schema");
  Buffer.add_char buffer ',';
  write_value (transit_of_schema db.serializable_schema);
  Buffer.add_char buffer ',';
  write_key (Wire.Keyword "datoms");
  Buffer.add_char buffer ',';
  Buffer.add_char buffer '[';
  List.iteri
    (fun index datom ->
      if index > 0 then Buffer.add_char buffer ',';
      write_value (transit_of_datom datom))
    db.serializable_datoms;
  Buffer.add_string buffer "]]]";
  Buffer.contents buffer
