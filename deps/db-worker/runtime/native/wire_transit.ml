module T = Transit_core.Json
module Json = Transit_native.Transit.Json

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

let scalar_to_transit (t : Wire.t) : T.value =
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
  | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ ->
      invalid_arg "compound Transit value is not a scalar"

let write_elements writer buffer values write_element =
  List.iteri
    (fun index value ->
      if index > 0 then Buffer.add_char buffer ',';
      write_element writer buffer value)
    values

let is_stringable_key = function
  | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ -> false
  | Wire.Nil | Wire.Bool _ | Wire.String _ | Wire.Int _ | Wire.Int64 _
  | Wire.Float _ | Wire.Binary _ | Wire.Keyword _ | Wire.Symbol _
  | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Date_ms _ | Wire.Uuid _
  | Wire.Uri _ ->
      true

let is_ground = is_stringable_key

(* Duplicate keys keep their first key representation and position but use
   their last value. Hash buckets only narrow the equality search; key matching
   still uses structural equality, preserving float edge-case semantics. *)
let iter_deduped_entries entries f =
  let buckets = Hashtbl.create 16 in
  let selected_rev = ref [] in
  List.iter
    (fun (key, value) ->
      let hash = Hashtbl.hash key in
      let bucket =
        match Hashtbl.find_opt buckets hash with
        | Some bucket -> bucket
        | None ->
            let bucket = ref [] in
            Hashtbl.add buckets hash bucket;
            bucket
      in
      let rec update = function
        | [] -> false
        | (existing_key, value_ref) :: rest ->
            if existing_key = key then begin
              value_ref := value;
              true
            end
            else update rest
      in
      if not (update !bucket) then begin
        let value_ref = ref value in
        bucket := (key, value_ref) :: !bucket;
        selected_rev := (key, value_ref) :: !selected_rev
      end)
    entries;
  List.iter
    (fun (key, value_ref) -> f (key, !value_ref))
    (List.rev !selected_rev)

let write_json_string buffer text = Yojson.Safe.write_string buffer text

let rec write_value ~verbose writer buffer wire =
  match wire with
  | Wire.Nil | Wire.Bool _ | Wire.String _ | Wire.Int _ | Wire.Int64 _
  | Wire.Float _ | Wire.Binary _ | Wire.Keyword _ | Wire.Symbol _
  | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Date_ms _ | Wire.Uuid _
  | Wire.Uri _ ->
      Json.write_fragment writer buffer (scalar_to_transit wire)
  | Wire.Array values ->
      Buffer.add_char buffer '[';
      write_elements writer buffer values (write_value ~verbose);
      Buffer.add_char buffer ']'
  | Wire.Map entries -> write_map_value ~verbose writer buffer entries
  | Wire.Set values ->
      write_tagged_array ~verbose writer buffer "set" (Wire.Array values)
  | Wire.List values ->
      write_tagged_array ~verbose writer buffer "list" (Wire.Array values)
  | Wire.Tagged (tag, value) ->
      write_tagged_array ~verbose writer buffer tag value

and write_tagged_array ~verbose writer buffer tag value =
  if verbose then begin
    Buffer.add_char buffer '{';
    write_json_string buffer ("~#" ^ tag);
    Buffer.add_char buffer ':';
    write_value ~verbose writer buffer value;
    Buffer.add_char buffer '}'
  end
  else begin
    Buffer.add_char buffer '[';
    Json.write_tag writer buffer tag;
    Buffer.add_char buffer ',';
    write_value ~verbose writer buffer value;
    Buffer.add_char buffer ']'
  end

and write_map_key writer buffer key =
  Json.write_map_key writer buffer (scalar_to_transit key)

and write_map_value ~verbose writer buffer entries =
  let write_entry first write_key_value (key, value) =
    if !first then first := false else Buffer.add_char buffer ',';
    write_key_value key value
  in
  if not (List.for_all (fun (key, _) -> is_stringable_key key) entries) then begin
    Buffer.add_char buffer '[';
    if verbose then write_json_string buffer "~#cmap"
    else Json.write_tag writer buffer "cmap";
    Buffer.add_string buffer ",[";
    let first = ref true in
    iter_deduped_entries entries
      (write_entry first (fun key value ->
        write_value ~verbose writer buffer key;
        Buffer.add_char buffer ',';
        write_value ~verbose writer buffer value));
    Buffer.add_string buffer "]]"
  end
  else if verbose then begin
    Buffer.add_char buffer '{';
    let first = ref true in
    iter_deduped_entries entries
      (write_entry first (fun key value ->
        write_map_key writer buffer key;
        Buffer.add_char buffer ':';
        write_value ~verbose writer buffer value));
    Buffer.add_char buffer '}'
  end
  else begin
    Buffer.add_string buffer "[\"^ \"";
    iter_deduped_entries entries
      (fun (key, value) ->
        Buffer.add_char buffer ',';
        write_map_key writer buffer key;
        Buffer.add_char buffer ',';
        write_value ~verbose writer buffer value);
    Buffer.add_char buffer ']'
  end

let write_root ~verbose writer buffer wire =
  if is_ground wire then begin
    if verbose then begin
      Buffer.add_char buffer '{';
      write_json_string buffer "~#'";
      Buffer.add_char buffer ':';
      write_value ~verbose writer buffer wire;
      Buffer.add_char buffer '}'
    end
    else begin
      Buffer.add_char buffer '[';
      write_json_string buffer "~#'";
      Buffer.add_char buffer ',';
      write_value ~verbose writer buffer wire;
      Buffer.add_char buffer ']'
    end
  end
  else write_value ~verbose writer buffer wire

let write_to_buffer ?(mode = Wire.Normal) buffer wire =
  let verbose = match mode with Wire.Normal -> false | Wire.Verbose -> true in
  let writer = Json.make_writer ~mode:(if verbose then T.Verbose else T.Normal) () in
  write_root ~verbose writer buffer wire

let to_string ?(mode = Wire.Normal) wire =
  let buffer = Buffer.create 4096 in
  write_to_buffer ~mode buffer wire;
  Buffer.contents buffer
