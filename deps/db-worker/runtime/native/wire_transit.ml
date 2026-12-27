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

let is_stringable_key = function
  | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ -> false
  | Wire.Nil | Wire.Bool _ | Wire.String _ | Wire.Int _ | Wire.Int64 _
  | Wire.Float _ | Wire.Binary _ | Wire.Keyword _ | Wire.Symbol _
  | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Date_ms _ | Wire.Uuid _
  | Wire.Uri _ ->
      true

let is_ground = is_stringable_key

let rec small_key_exists key = function
  | [] -> false
  | (other, _) :: rest -> other = key || small_key_exists key rest

let rec small_entries_have_duplicate_key = function
  | [] -> false
  | (key, _) :: rest ->
      small_key_exists key rest || small_entries_have_duplicate_key rest

let large_entries_have_duplicate_key entries =
  let seen = Hashtbl.create 16 in
  let rec loop = function
    | [] -> false
    | (key, _) :: rest ->
        if Hashtbl.mem seen key then true
        else begin
          Hashtbl.add seen key ();
          loop rest
        end
  in
  loop entries

let entries_have_duplicate_key entries =
  if List.length entries <= 8 then small_entries_have_duplicate_key entries
  else large_entries_have_duplicate_key entries

(* Duplicate keys keep their first key representation and position but use
   their last value. Most response maps have no duplicates; keep those on the
   original entries without per-key refs. Hash buckets only narrow the equality
   search in the rare duplicate path; key matching still uses structural
   equality, preserving float edge-case semantics. *)
let iter_deduped_entries entries f =
  if not (entries_have_duplicate_key entries) then List.iter f entries
  else begin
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
  end

let json_hex_digit n = Char.chr (if n < 10 then n + Char.code '0' else n + 87)

(* Keep the escaping contract exactly aligned with Yojson while avoiding its
   per-string [ref] cell. Responses contain many small map keys and strings,
   and that cell dominated this writer's allocation even when nothing needed
   escaping. *)
let rec write_json_string_body buffer text len start index =
  if index >= len then Buffer.add_substring buffer text start (len - start)
  else begin
    match text.[index] with
    | '"' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\\"";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\\' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\\\";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\b' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\b";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\012' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\f";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\n' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\n";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\r' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\r";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\t' ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\t";
        write_json_string_body buffer text len (index + 1) (index + 1)
    | '\x00' .. '\x1f' | '\x7f' as c ->
        Buffer.add_substring buffer text start (index - start);
        Buffer.add_string buffer "\\u00";
        Buffer.add_char buffer (json_hex_digit (Char.code c lsr 4));
        Buffer.add_char buffer (json_hex_digit (Char.code c land 0xf));
        write_json_string_body buffer text len (index + 1) (index + 1)
    | _ -> write_json_string_body buffer text len start (index + 1)
  end

let write_json_string buffer text =
  Buffer.add_char buffer '"';
  write_json_string_body buffer text (String.length text) 0 0;
  Buffer.add_char buffer '"'

let write_scalar_value context buffer wire =
  match wire with
  | Wire.String text ->
      write_json_string buffer (Transit_json.escaped_string text)
  | Wire.Binary text ->
      write_json_string buffer ("~b" ^ Transit_core.Json.Internal.base64_encode text)
  | Wire.Keyword text ->
      write_json_string buffer (Transit_json.write_keyword_cache context text)
  | Wire.Symbol text ->
      write_json_string buffer
        (Transit_json.write_cache_token context ("~$" ^ text))
  | Wire.Big_decimal text -> write_json_string buffer ("~f" ^ text)
  | Wire.Big_int text -> write_json_string buffer ("~n" ^ text)
  | Wire.Date_ms milliseconds ->
      let text =
        match context.mode with
        | T.Normal -> "~m" ^ Int64.to_string milliseconds
        | T.Verbose -> "~t" ^ Transit_json.iso_of_milliseconds milliseconds
      in
      write_json_string buffer text
  | Wire.Uuid text -> write_json_string buffer ("~u" ^ text)
  | Wire.Uri text -> write_json_string buffer ("~r" ^ text)
  | Wire.Nil | Wire.Bool _ | Wire.Int _ | Wire.Int64 _ | Wire.Float _ ->
      Yojson.Safe.to_buffer buffer
        (Transit_json.yojson_of_value context (scalar_to_transit wire))
  | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ ->
      invalid_arg "compound Transit value is not a scalar"

let rec write_value ~verbose context buffer wire =
  match wire with
  | Wire.Nil | Wire.Bool _ | Wire.String _ | Wire.Int _ | Wire.Int64 _
  | Wire.Float _ | Wire.Binary _ | Wire.Keyword _ | Wire.Symbol _
  | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Date_ms _ | Wire.Uuid _
  | Wire.Uri _ -> write_scalar_value context buffer wire
  | Wire.Array values ->
      Buffer.add_char buffer '[';
      write_value_elements ~verbose context buffer 0 values;
      Buffer.add_char buffer ']'
  | Wire.Map entries -> write_map_value ~verbose context buffer entries
  | Wire.Set values ->
      write_tagged_array ~verbose context buffer "set" (Wire.Array values)
  | Wire.List values ->
      write_tagged_array ~verbose context buffer "list" (Wire.Array values)
  | Wire.Tagged (tag, value) ->
      write_tagged_array ~verbose context buffer tag value

and write_value_elements ~verbose context buffer index values =
  match values with
  | [] -> ()
  | value :: rest ->
      if index > 0 then Buffer.add_char buffer ',';
      write_value ~verbose context buffer value;
      write_value_elements ~verbose context buffer (index + 1) rest

and write_tagged_array ~verbose context buffer tag value =
  if verbose then begin
    Buffer.add_char buffer '{';
    write_json_string buffer ("~#" ^ tag);
    Buffer.add_char buffer ':';
    write_value ~verbose context buffer value;
    Buffer.add_char buffer '}'
  end
  else begin
    Buffer.add_char buffer '[';
    write_json_string buffer
      (Transit_json.write_cache_any context ("~#" ^ tag));
    Buffer.add_char buffer ',';
    write_value ~verbose context buffer value;
    Buffer.add_char buffer ']'
  end

and write_map_key context buffer key =
  match Transit_json.key_string context (scalar_to_transit key) with
  | Some key -> write_json_string buffer key
  | None -> assert false

and write_map_value ~verbose context buffer entries =
  let write_entry first write_key_value (key, value) =
    if !first then first := false else Buffer.add_char buffer ',';
    write_key_value key value
  in
  if not (List.for_all (fun (key, _) -> is_stringable_key key) entries) then begin
    Buffer.add_char buffer '[';
    write_json_string buffer
      (Transit_json.write_cache_any context "~#cmap");
    Buffer.add_string buffer ",[";
    let first = ref true in
    iter_deduped_entries entries
      (write_entry first (fun key value ->
        write_value ~verbose context buffer key;
        Buffer.add_char buffer ',';
        write_value ~verbose context buffer value));
    Buffer.add_string buffer "]]"
  end
  else if verbose then begin
    Buffer.add_char buffer '{';
    let first = ref true in
    iter_deduped_entries entries
      (write_entry first (fun key value ->
        write_map_key context buffer key;
        Buffer.add_char buffer ':';
        write_value ~verbose context buffer value));
    Buffer.add_char buffer '}'
  end
  else begin
    Buffer.add_string buffer "[\"^ \"";
    iter_deduped_entries entries
      (fun (key, value) ->
        Buffer.add_char buffer ',';
        write_map_key context buffer key;
        Buffer.add_char buffer ',';
        write_value ~verbose context buffer value);
    Buffer.add_char buffer ']'
  end

let write_root ~verbose context buffer wire =
  if is_ground wire then begin
    if verbose then begin
      Buffer.add_char buffer '{';
      write_json_string buffer "~#'";
      Buffer.add_char buffer ':';
      write_value ~verbose context buffer wire;
      Buffer.add_char buffer '}'
    end
    else begin
      Buffer.add_char buffer '[';
      write_json_string buffer "~#'";
      Buffer.add_char buffer ',';
      write_value ~verbose context buffer wire;
      Buffer.add_char buffer ']'
    end
  end
  else write_value ~verbose context buffer wire

let write_to_buffer ?(mode = Wire.Normal) buffer wire =
  let verbose = match mode with Wire.Normal -> false | Wire.Verbose -> true in
  let context =
    Transit_json.make_write_context (if verbose then T.Verbose else T.Normal)
  in
  write_root ~verbose context buffer wire

let buffer_size_hint wire =
  let cap = 16 * 1024 * 1024 in
  let add left right =
    if left >= cap || right >= cap then cap else min cap (left + right)
  in
  let text_size text = add (String.length text) 16 in
  let rec size wire =
    match wire with
    | Wire.Nil | Wire.Bool _ -> 8
    | Wire.String text | Wire.Keyword text | Wire.Symbol text
    | Wire.Big_decimal text | Wire.Big_int text | Wire.Uuid text
    | Wire.Uri text ->
        text_size text
    | Wire.Binary payload ->
        add (((String.length payload + 2) / 3 * 4)) 16
    | Wire.Int _ | Wire.Int64 _ | Wire.Float _ | Wire.Date_ms _ -> 24
    | Wire.Array values | Wire.List values | Wire.Set values ->
        List.fold_left (fun total value -> add total (add (size value) 1)) 2 values
    | Wire.Map entries ->
        List.fold_left
          (fun total (key, value) ->
            add total (add (size key) (add (size value) 4)))
          8 entries
    | Wire.Tagged (tag, value) ->
        add (text_size tag) (add (size value) 8)
  in
  max 4096 (add (size wire) 64)

let to_string ?(mode = Wire.Normal) wire =
  let buffer = Buffer.create (buffer_size_hint wire) in
  write_to_buffer ~mode buffer wire;
  Buffer.contents buffer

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
