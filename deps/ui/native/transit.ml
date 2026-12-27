(* Native Transit codec for deps/ui — adapted from transit_json.ml
   in deps/db-worker/runtime/native (cache-corrected fork of
   melange-transit-native so frames round-trip identically to the
   daemon), plus the Wire.t adapter from core/transit.ml. *)

(* Native Transit JSON codec.

   Copied from melange-transit-native 0.1.2 (lib/native/transit.ml,
   RCmerci/melange-transit) with fixes to the read/write cache handling so
   Normal-mode roundtrips match transit-js semantics:

   - key_string now caches every >3-char map key (~u, ~i, ~d, ~m, ~n, ~f,
     ~b, ~r, escaped strings), not just ~:/~$/plain strings. The reader
     caches every >3-char map key, so skipping them on write desynced all
     subsequent ^N cache references.
   - Float map keys encode as ~d (transit-js emitDouble), not ~i.
   - decode_tagged_string no longer treats "^ " (the array-map marker) as a
     cache reference.
   - decode_map_key only resolves ^N refs of length <= 3; longer ^-keys are
     literal strings (transit-js isCacheable ordering).
   - Edn conversion helpers from the upstream module are omitted here; the
     worker only needs of_string/to_string. *)

include Transit_core.Json
open Internal

let max_safe_integer = 9_007_199_254_740_991L
let min_safe_integer = Int64.neg max_safe_integer
let min_transit_int_number = -2_147_483_648.
let max_transit_int_number = 2_147_483_647.

type cache = {
  values : (string, int) Hashtbl.t;
  mutable next_index : int;
}

type write_context = {
  mode : mode;
  cache : cache;
}

type cached =
  | Cached_value of Wire.t
  | Cached_tag of string

type read_context = {
  cache : (int, cached) Hashtbl.t;
  mutable next_cache_index : int;
}

let make_cache () = { values = Hashtbl.create 16; next_index = 0 }
let make_write_context mode = { mode; cache = make_cache () }
let make_read_context () =
  { cache = Hashtbl.create 16; next_cache_index = 0 }

let max_cache_entries = 44 * 44

let base44_digits =
  "0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ["

let rec base44_encode index =
  let digit = base44_digits.[index mod 44] in
  let rest = index / 44 in
  if rest = 0 then String.make 1 digit else base44_encode rest ^ String.make 1 digit

(* The cache alphabet is the contiguous ASCII range '0' through '['.
   Decode directly after the caret, without copying every cache token. *)
let cache_index text =
  let value = ref 0 in
  for i = 1 to String.length text - 1 do
    let digit = Char.code text.[i] - Char.code '0' in
    if digit < 0 || digit >= 44 then decode_error ("invalid Transit cache code: " ^ text);
    value := (!value * 44) + digit
  done;
  !value

let cacheable_token text =
  String.length text > 3
  &&
  match text.[0], text.[1] with
  | '~', (':' | '$') -> true
  | _ -> false

let cacheable_any text = String.length text > 3

let write_cache_any context text =
  if context.mode = Verbose || not (cacheable_any text) then text
  else (
    if context.cache.next_index = max_cache_entries then (
      Hashtbl.clear context.cache.values;
      context.cache.next_index <- 0);
    match Hashtbl.find_opt context.cache.values text with
    | Some index -> "^" ^ base44_encode index
    | None ->
        let index = context.cache.next_index in
        context.cache.next_index <- index + 1;
        Hashtbl.add context.cache.values text index;
        text)

let write_cache_token context text =
  if cacheable_token text then write_cache_any context text else text

let add_read_cache_entry context entry =
  if context.next_cache_index = max_cache_entries then
    context.next_cache_index <- 0;
  Hashtbl.replace context.cache context.next_cache_index entry;
  context.next_cache_index <- context.next_cache_index + 1

let read_cache_value context text value =
  if cacheable_any text then add_read_cache_entry context (Cached_value value);
  value

let read_cache_tag context text =
  if cacheable_any text then add_read_cache_entry context (Cached_tag text);
  text

let escaped_string text =
  if String.length text = 0 then text
  else
    match text.[0] with
    | '~' | '^' | '`' -> "~" ^ text
    | _ -> text

let base64_decode text =
  let value = function
    | 'A' .. 'Z' as char -> Char.code char - Char.code 'A'
    | 'a' .. 'z' as char -> Char.code char - Char.code 'a' + 26
    | '0' .. '9' as char -> Char.code char - Char.code '0' + 52
    | '+' -> 62
    | '/' -> 63
    | char -> decode_error (Printf.sprintf "invalid base64 character: %C" char)
  in
  let len = String.length text in
  if len mod 4 <> 0 then decode_error "invalid base64 length";
  let output = Buffer.create ((len / 4) * 3) in
  let rec loop offset =
    if offset < len then (
      let c0 = value text.[offset] in
      let c1 = value text.[offset + 1] in
      let has_c2 = not (Char.equal text.[offset + 2] '=') in
      let has_c3 = not (Char.equal text.[offset + 3] '=') in
      let c2 = if has_c2 then value text.[offset + 2] else 0 in
      let c3 = if has_c3 then value text.[offset + 3] else 0 in
      Buffer.add_char output (Char.chr ((c0 lsl 2) lor (c1 lsr 4)));
      if has_c2 then
        Buffer.add_char output
          (Char.chr (((c1 land 0x0f) lsl 4) lor (c2 lsr 2)));
      if has_c3 then
        Buffer.add_char output
          (Char.chr (((c2 land 0x03) lsl 6) lor c3));
      loop (offset + 4))
  in
  loop 0;
  Buffer.contents output

let iso_of_milliseconds milliseconds =
  let seconds = Int64.to_float milliseconds /. 1000. in
  match Ptime.of_float_s seconds with
  | None -> decode_error ("invalid Transit date: " ^ Int64.to_string milliseconds)
  | Some time ->
      let (year, month, day), ((hour, minute, second), _tz) =
        Ptime.to_date_time time
      in
      let millisecond =
        Int64.(to_int (rem (abs milliseconds) 1000L))
      in
      Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" year month day
        hour minute second millisecond

let milliseconds_of_iso text =
  match Ptime.of_rfc3339 text with
  | Error _ -> decode_error ("invalid Transit date: " ^ text)
  | Ok (time, _tz_offset, _tz_count) ->
      let seconds = Ptime.to_float_s time in
      Int64.of_float (Float.round (seconds *. 1000.))

let int64_is_safe_integer value =
  Int64.compare value min_safe_integer >= 0
  && Int64.compare value max_safe_integer <= 0

(* Direct wire writer.  Production frames are large enough that
   materializing every array/map as a second Yojson tree dominates the daemon
   round trip. *)
let wire_stringable_key = function
  | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ -> false
  | Wire.Nil | Wire.Bool _ | Wire.String _ | Wire.Int _ | Wire.Int64 _
  | Wire.Float _ | Wire.Binary _ | Wire.Keyword _ | Wire.Symbol _
  | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Date_ms _ | Wire.Uuid _
  | Wire.Uri _ ->
      true

let wire_key_string context = function
  | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ -> None
  | wire ->
      let raw =
        match wire with
        | Wire.Nil -> "~_"
        | Wire.Bool true -> "~?t"
        | Wire.Bool false -> "~?f"
        | Wire.String text -> escaped_string text
        | Wire.Int value -> "~i" ^ string_of_int value
        | Wire.Int64 value -> "~i" ^ Int64.to_string value
        | Wire.Float value -> "~d" ^ Yojson.Safe.to_string (`Float value)
        | Wire.Binary text -> "~b" ^ base64_encode text
        | Wire.Keyword text -> "~:" ^ text
        | Wire.Symbol text -> "~$" ^ text
        | Wire.Big_decimal text -> "~f" ^ text
        | Wire.Big_int text -> "~n" ^ text
        | Wire.Date_ms milliseconds ->
            (match context.mode with
            | Normal -> "~m" ^ Int64.to_string milliseconds
            | Verbose -> "~t" ^ iso_of_milliseconds milliseconds)
        | Wire.Uuid text -> "~u" ^ text
        | Wire.Uri text -> "~r" ^ text
        | Wire.Array _ | Wire.List _ | Wire.Map _ | Wire.Set _ | Wire.Tagged _ -> ""
      in
      Some (write_cache_any context raw)

let rec small_wire_key_exists key = function
  | [] -> false
  | (other, _) :: rest -> other = key || small_wire_key_exists key rest

let rec small_wire_entries_have_duplicate_key = function
  | [] -> false
  | (key, _) :: rest ->
      small_wire_key_exists key rest || small_wire_entries_have_duplicate_key rest

let large_wire_entries_have_duplicate_key entries =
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

let wire_entries_have_duplicate_key entries =
  if List.length entries <= 8 then small_wire_entries_have_duplicate_key entries
  else large_wire_entries_have_duplicate_key entries

(* Duplicate keys keep their first key representation and position but use
   their last value, matching [dedupe_entries]. Most response maps have no
   duplicates; keep those on the original entries without per-key refs. *)
let iter_deduped_wire_entries entries f =
  if not (wire_entries_have_duplicate_key entries) then List.iter f entries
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

let write_json_string buffer text = Yojson.Safe.write_string buffer text

let rec write_wire_value context buffer wire =
  match wire with
  | Wire.Nil -> Buffer.add_string buffer "null"
  | Wire.Bool value -> Buffer.add_string buffer (if value then "true" else "false")
  | Wire.String text -> write_json_string buffer (escaped_string text)
  | Wire.Int value -> Buffer.add_string buffer (string_of_int value)
  | Wire.Int64 value ->
      if int64_is_safe_integer value then Buffer.add_string buffer (Int64.to_string value)
      else write_json_string buffer ("~i" ^ Int64.to_string value)
  | Wire.Float value -> Yojson.Safe.to_buffer buffer (`Float value)
  | Wire.Binary text -> write_json_string buffer ("~b" ^ base64_encode text)
  | Wire.Keyword text -> write_json_string buffer (write_cache_token context ("~:" ^ text))
  | Wire.Symbol text -> write_json_string buffer (write_cache_token context ("~$" ^ text))
  | Wire.Big_decimal text -> write_json_string buffer ("~f" ^ text)
  | Wire.Big_int text -> write_json_string buffer ("~n" ^ text)
  | Wire.Date_ms milliseconds ->
      write_json_string buffer
        (match context.mode with
        | Normal -> "~m" ^ Int64.to_string milliseconds
        | Verbose -> "~t" ^ iso_of_milliseconds milliseconds)
  | Wire.Uuid text -> write_json_string buffer ("~u" ^ text)
  | Wire.Uri text -> write_json_string buffer ("~r" ^ text)
  | Wire.Array values ->
      Buffer.add_char buffer '[';
      write_wire_elements context buffer 0 values;
      Buffer.add_char buffer ']'
  | Wire.Map entries -> write_wire_map context buffer entries
  | Wire.Set values -> write_wire_tagged context buffer "set" (Wire.Array values)
  | Wire.List values -> write_wire_tagged context buffer "list" (Wire.Array values)
  | Wire.Tagged (tag, value) -> write_wire_tagged context buffer tag value

and write_wire_elements context buffer index values =
  match values with
  | [] -> ()
  | value :: rest ->
      if index > 0 then Buffer.add_char buffer ',';
      write_wire_value context buffer value;
      write_wire_elements context buffer (index + 1) rest

and write_wire_tagged context buffer tag value =
  if context.mode = Verbose then begin
    Buffer.add_char buffer '{';
    write_json_string buffer ("~#" ^ tag);
    Buffer.add_char buffer ':';
    write_wire_value context buffer value;
    Buffer.add_char buffer '}'
  end
  else begin
    Buffer.add_char buffer '[';
    write_json_string buffer (write_cache_any context ("~#" ^ tag));
    Buffer.add_char buffer ',';
    write_wire_value context buffer value;
    Buffer.add_char buffer ']'
  end

and write_wire_map_key context buffer key =
  match wire_key_string context key with
  | Some key -> write_json_string buffer key
  | None -> assert false

and write_wire_map context buffer entries =
  let write_entry first write_key_value (key, value) =
    if !first then first := false else Buffer.add_char buffer ',';
    write_key_value key value
  in
  if not (List.for_all (fun (key, _) -> wire_stringable_key key) entries) then begin
    Buffer.add_char buffer '[';
    write_json_string buffer (write_cache_any context "~#cmap");
    Buffer.add_string buffer ",[";
    let first = ref true in
    iter_deduped_wire_entries entries
      (write_entry first (fun key value ->
        write_wire_value context buffer key;
        Buffer.add_char buffer ',';
        write_wire_value context buffer value));
    Buffer.add_string buffer "]]"
  end
  else if context.mode = Verbose then begin
    Buffer.add_char buffer '{';
    let first = ref true in
    iter_deduped_wire_entries entries
      (write_entry first (fun key value ->
        write_wire_map_key context buffer key;
        Buffer.add_char buffer ':';
        write_wire_value context buffer value));
    Buffer.add_char buffer '}'
  end
  else begin
    Buffer.add_string buffer "[\"^ \"";
    iter_deduped_wire_entries entries
      (fun (key, value) ->
        Buffer.add_char buffer ',';
        write_wire_map_key context buffer key;
        Buffer.add_char buffer ',';
        write_wire_value context buffer value);
    Buffer.add_char buffer ']'
  end

let write_wire_root ?(mode = Normal) buffer wire =
  let context = make_write_context mode in
  let ground =
    match wire with
    | Wire.Nil | Wire.Bool _ | Wire.String _ | Wire.Int _ | Wire.Int64 _
    | Wire.Float _ | Wire.Binary _ | Wire.Keyword _ | Wire.Symbol _
    | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Date_ms _ | Wire.Uuid _
    | Wire.Uri _ ->
        true
    | Wire.Array _ | Wire.Map _ | Wire.Set _ | Wire.List _ | Wire.Tagged _ -> false
  in
  if ground then begin
    if mode = Verbose then begin
      Buffer.add_char buffer '{';
      write_json_string buffer "~#'";
      Buffer.add_char buffer ':';
      write_wire_value context buffer wire;
      Buffer.add_char buffer '}'
    end
    else begin
      Buffer.add_char buffer '[';
      write_json_string buffer "~#'";
      Buffer.add_char buffer ',';
      write_wire_value context buffer wire;
      Buffer.add_char buffer ']'
    end
  end
  else write_wire_value context buffer wire

let wire_buffer_size_hint wire =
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
    | Wire.Binary payload -> add (((String.length payload + 2) / 3) * 4) 16
    | Wire.Int _ | Wire.Int64 _ | Wire.Float _ | Wire.Date_ms _ -> 24
    | Wire.Array values | Wire.List values | Wire.Set values ->
        List.fold_left (fun total value -> add total (add (size value) 1)) 2 values
    | Wire.Map entries ->
        List.fold_left
          (fun total (key, value) -> add total (add (size key) (add (size value) 4)))
          8 entries
    | Wire.Tagged (tag, value) -> add (text_size tag) (add (size value) 8)
  in
  max 4096 (add (size wire) 64)

let string_of_wire ?(mode = Normal) wire =
  let buffer = Buffer.create (wire_buffer_size_hint wire) in
  write_wire_root ~mode buffer wire;
  Buffer.contents buffer

let decode_cache_ref context text =
  let index = cache_index text in
  match Hashtbl.find_opt context.cache index with
  | Some (Cached_value value) -> value
  | Some (Cached_tag tag) -> Wire.String tag
  | None -> decode_error ("unknown Transit cache code: " ^ text)

let decode_cache_tag_ref context text =
  let index = cache_index text in
  match Hashtbl.find_opt context.cache index with
  | Some (Cached_tag tag) -> Some tag
  | Some (Cached_value _) -> None
  | None -> decode_error ("unknown Transit cache code: " ^ text)

let min_transit_int64 = -2_147_483_648L
let max_transit_int64 = 2_147_483_647L

let transit_int_wire text =
  match Int64.of_string_opt text with
  | Some value
    when Int64.compare value min_transit_int64 >= 0
         && Int64.compare value max_transit_int64 <= 0 ->
      Wire.Int (Int64.to_int value)
  | Some value -> Wire.Int64 value
  | None -> decode_error ("invalid Transit integer: " ^ text)

let number_wire value =
  match classify_float value with
  | FP_normal | FP_subnormal | FP_zero when Float.equal value (floor value) ->
      if value >= min_transit_int_number && value <= max_transit_int_number then
        Wire.Int (int_of_float value)
      else (
        let int64 = Int64.of_float value in
        if Float.equal (Int64.to_float int64) value then Wire.Int64 int64
        else Wire.Float value)
  | FP_normal | FP_subnormal | FP_zero | FP_nan | FP_infinite -> Wire.Float value

let decode_tagged_wire_string ?(cache_token = true) context text =
  let len = String.length text in
  if len = 0 then Wire.String text
  else if
    Char.equal text.[0] '^'
    && len > 1
    && not (Char.equal text.[1] ' ')
  then decode_cache_ref context text
  else if not (Char.equal text.[0] '~') then Wire.String text
  else if len = 1 then decode_error "invalid Transit escape"
  else
    let rep = String.sub text 2 (len - 2) in
    match text.[1] with
    | '~' | '^' | '`' -> Wire.String (String.sub text 1 (len - 1))
    | '_' -> Wire.Nil
    | '?' -> (
        match rep with
        | "t" -> Wire.Bool true
        | "f" -> Wire.Bool false
        | _ -> decode_error ("invalid Transit boolean: " ^ text))
    | ':' ->
        if cache_token then read_cache_value context text (Wire.Keyword rep)
        else Wire.Keyword rep
    | '$' ->
        if cache_token then read_cache_value context text (Wire.Symbol rep)
        else Wire.Symbol rep
    | 'i' -> transit_int_wire rep
    | 'n' -> Wire.Big_int rep
    | 'f' -> Wire.Big_decimal rep
    | 'd' -> (
        match float_of_string_opt rep with
        | Some value -> Wire.Float value
        | None -> decode_error ("invalid Transit double: " ^ text))
    | 'b' -> Wire.Binary (base64_decode rep)
    | 'm' -> (
        match Int64.of_string_opt rep with
        | Some milliseconds -> Wire.Date_ms milliseconds
        | None -> decode_error ("invalid Transit date: " ^ text))
    | 't' -> Wire.Date_ms (milliseconds_of_iso rep)
    | 'u' -> Wire.Uuid rep
    | 'r' -> Wire.Uri rep
    | 'c' -> Wire.String rep
    | _ -> decode_error ("unsupported Transit tag: " ^ text)

let rec wire_of_yojson context = function
  | `Null -> Wire.Nil
  | `Bool value -> Wire.Bool value
  | `Int value -> number_wire (Float.of_int value)
  | `Intlit value -> transit_int_wire value
  | `Float value -> number_wire value
  | `String text -> decode_tagged_wire_string context text
  | `List values -> wire_of_array context values
  | `Assoc [ (tag, value) ]
    when String.length tag > 2
         && Char.equal tag.[0] '~'
         && Char.equal tag.[1] '#' ->
      verbose_tagged_wire_value context tag value
  | `Assoc entries ->
      Wire.Map
        (List.map
           (fun (key, value) ->
             let key = decode_wire_map_key context key in
             let value = wire_of_yojson context value in
             (key, value))
           entries)
  | `Tuple _ | `Variant _ ->
      decode_error "Transit JSON must be standard JSON"

and wire_of_array context = function
  | [ `String "~#'"; value ] -> wire_of_yojson context value
  | `String "^ " :: values -> wire_map_of_string_key_flat_array context values
  | [ `String raw_tag; value ] -> (
      match wire_array_tag context raw_tag with
      | Some tag -> tagged_wire_array_value context tag value
      | None ->
          let first = wire_of_yojson context (`String raw_tag) in
          let second = wire_of_yojson context value in
          Wire.Array [ first; second ])
  | values -> Wire.Array (List.map (wire_of_yojson context) values)

and tagged_wire_array_value context tag value =
  match tag, value with
  | "~#set", `List values -> Wire.Set (List.map (wire_of_yojson context) values)
  | "~#list", `List values -> Wire.List (List.map (wire_of_yojson context) values)
  | "~#cmap", `List values -> wire_map_of_flat_array context values
  | _ ->
      Wire.Tagged (String.sub tag 2 (String.length tag - 2), wire_of_yojson context value)

and wire_map_of_flat_array context values =
  wire_map_entries context (wire_of_yojson context) values

and wire_map_of_string_key_flat_array context values =
  wire_map_entries context (function
    | `String key -> decode_wire_map_key context key
    | key -> wire_of_yojson context key) values

and wire_map_entries context decode_key values =
  (* Cache writes must follow wire order, including keys preceding values. *)
  let[@tail_mod_cons] rec loop = function
    | [] -> []
    | key :: value :: rest ->
        let key = decode_key key in
        let value = wire_of_yojson context value in
        (key, value) :: loop rest
    | [ _ ] -> decode_error "Transit map expects an even number of entries"
  in
  Wire.Map (loop values)

and wire_array_tag context tag =
  if String.length tag > 1 && Char.equal tag.[0] '^' then
    decode_cache_tag_ref context tag
  else if
    String.length tag > 2
    && Char.equal tag.[0] '~'
    && Char.equal tag.[1] '#'
  then Some (read_cache_tag context tag)
  else None

and decode_wire_map_key context key =
  let len = String.length key in
  if
    len > 1
    && len <= 3
    && Char.equal key.[0] '^'
    && not (Char.equal key.[1] ' ')
  then decode_cache_ref context key
  else if Char.equal key.[0] '^' then
    (* a >3-char key starting with '^' is a literal string key, not a
       cache reference (transit-js: isCacheable wins over isCacheCode
       for map keys) *)
    read_cache_value context key (Wire.String key)
  else
    let value = decode_tagged_wire_string ~cache_token:false context key in
    read_cache_value context key value

and verbose_tagged_wire_value context tag value =
  match tag, value with
  | "~#'", value -> wire_of_yojson context value
  | "~#set", `List values -> Wire.Set (List.map (wire_of_yojson context) values)
  | "~#list", `List values -> Wire.List (List.map (wire_of_yojson context) values)
  | "~#cmap", `List values -> wire_map_of_flat_array context values
  | _ when String.length tag > 2 ->
      Wire.Tagged (String.sub tag 2 (String.length tag - 2), wire_of_yojson context value)
  | _ -> decode_error ("invalid Transit verbose tag: " ^ tag)

(* Direct Transit JSON reader.  It constructs wire values while scanning the
   input instead of materializing the whole response first as a Yojson tree.
   The Yojson reader remains for lexbuf compatibility. *)
type json_parser = { jp_text : string; mutable jp_pos : int }

let json_error parser message =
  decode_error (Printf.sprintf "%s at JSON byte %d" message parser.jp_pos)

let json_eof parser = parser.jp_pos >= String.length parser.jp_text

let json_peek parser =
  if json_eof parser then '\000' else parser.jp_text.[parser.jp_pos]

let rec json_skip_ws parser =
  if not (json_eof parser) then
    match json_peek parser with
    | ' ' | '\t' | '\n' | '\r' ->
        parser.jp_pos <- parser.jp_pos + 1;
        json_skip_ws parser
    | _ -> ()

let json_expect parser expected =
  if json_eof parser || parser.jp_text.[parser.jp_pos] <> expected then
    json_error parser (Printf.sprintf "expected %C" expected)
  else parser.jp_pos <- parser.jp_pos + 1

let json_expect_literal parser literal =
  let len = String.length literal in
  if parser.jp_pos + len > String.length parser.jp_text
     || String.sub parser.jp_text parser.jp_pos len <> literal
  then json_error parser ("invalid JSON literal, expected " ^ literal);
  parser.jp_pos <- parser.jp_pos + len

let json_hex_value parser offset =
  if offset + 4 > String.length parser.jp_text then
    json_error parser "unterminated unicode escape";
  let value = ref 0 in
  for i = offset to offset + 3 do
    let digit =
      match parser.jp_text.[i] with
      | '0' .. '9' as c -> Char.code c - Char.code '0'
      | 'a' .. 'f' as c -> Char.code c - Char.code 'a' + 10
      | 'A' .. 'F' as c -> Char.code c - Char.code 'A' + 10
      | _ -> json_error parser "invalid unicode escape"
    in
    value := (!value lsl 4) lor digit
  done;
  !value

let add_utf8_raw buffer codepoint =
  if codepoint < 0x80 then Buffer.add_char buffer (Char.chr codepoint)
  else if codepoint < 0x800 then begin
    Buffer.add_char buffer (Char.chr (0xC0 lor (codepoint lsr 6)));
    Buffer.add_char buffer (Char.chr (0x80 lor (codepoint land 0x3F)))
  end
  else if codepoint < 0x10000 then begin
    Buffer.add_char buffer (Char.chr (0xE0 lor (codepoint lsr 12)));
    Buffer.add_char buffer (Char.chr (0x80 lor ((codepoint lsr 6) land 0x3F)));
    Buffer.add_char buffer (Char.chr (0x80 lor (codepoint land 0x3F)))
  end
  else begin
    Buffer.add_char buffer (Char.chr (0xF0 lor (codepoint lsr 18)));
    Buffer.add_char buffer (Char.chr (0x80 lor ((codepoint lsr 12) land 0x3F)));
    Buffer.add_char buffer (Char.chr (0x80 lor ((codepoint lsr 6) land 0x3F)));
    Buffer.add_char buffer (Char.chr (0x80 lor (codepoint land 0x3F)))
  end

let rec scan_json_string_end parser text len i =
  if i >= len then json_error parser "unterminated string";
  match text.[i] with
  | '"' -> i + 1
  | '\\' -> -(i + 1)
  | c when Char.code c < 0x20 -> json_error parser "unescaped control character"
  | _ -> scan_json_string_end parser text len (i + 1)

let parse_json_string parser =
  json_expect parser '"';
  let text = parser.jp_text in
  let len = String.length text in
  let start = parser.jp_pos in
  let end_marker = scan_json_string_end parser text len start in
  if end_marker > 0 then begin
    let end_pos = end_marker - 1 in
    parser.jp_pos <- end_pos + 1;
    String.sub text start (end_pos - start)
  end
  else begin
    let first_escape = (-end_marker) - 1 in
      let buffer = Buffer.create ((first_escape - start) + 16) in
      let flush_chunk chunk_start end_pos =
        if end_pos > chunk_start then
          Buffer.add_substring buffer text chunk_start (end_pos - chunk_start)
      in
      let parse_unicode_escape pos =
        let code = json_hex_value parser pos in
        pos + 4, code
      in
      let rec loop i chunk_start =
        if i >= len then json_error parser "unterminated string";
        match text.[i] with
        | '"' ->
            flush_chunk chunk_start i;
            parser.jp_pos <- i + 1;
            Buffer.contents buffer
        | '\\' ->
            flush_chunk chunk_start i;
            if i + 1 >= len then json_error parser "unterminated escape";
            let next =
              match text.[i + 1] with
              | '"' -> Buffer.add_char buffer '"'; i + 2
              | '\\' -> Buffer.add_char buffer '\\'; i + 2
              | '/' -> Buffer.add_char buffer '/'; i + 2
              | 'b' -> Buffer.add_char buffer '\b'; i + 2
              | 'f' -> Buffer.add_char buffer '\012'; i + 2
              | 'n' -> Buffer.add_char buffer '\n'; i + 2
              | 'r' -> Buffer.add_char buffer '\r'; i + 2
              | 't' -> Buffer.add_char buffer '\t'; i + 2
              | 'u' ->
                  let after_high, code = parse_unicode_escape (i + 2) in
                  if code >= 0xD800 && code <= 0xDBFF then begin
                    if after_high + 1 >= len
                       || text.[after_high] <> '\\'
                       || text.[after_high + 1] <> 'u'
                    then json_error parser "missing low surrogate escape";
                    let after_low, low = parse_unicode_escape (after_high + 2) in
                    if low < 0xDC00 || low > 0xDFFF then
                      json_error parser "invalid low surrogate escape";
                    let codepoint =
                      0x10000 + ((code - 0xD800) lsl 10) + low - 0xDC00
                    in
                    add_utf8_raw buffer codepoint;
                    after_low
                  end
                  else begin
                    (* Yojson preserves a lone low surrogate as its three-byte
                       UTF-8 bit pattern even though it is not a scalar. *)
                    add_utf8_raw buffer code;
                    after_high
                  end
              | _ -> json_error parser "invalid escape"
            in
            loop next next
        | c when Char.code c < 0x20 -> json_error parser "unescaped control character"
        | _ -> loop (i + 1) chunk_start
      in
      loop first_escape start
  end

let parse_json_number parser =
  let text = parser.jp_text in
  let len = String.length text in
  let start = parser.jp_pos in
  if json_peek parser = '-' then parser.jp_pos <- parser.jp_pos + 1;
  let digit_start = parser.jp_pos in
  if (not (json_eof parser)) && json_peek parser = '0' then begin
    parser.jp_pos <- parser.jp_pos + 1;
    if (not (json_eof parser)) && json_peek parser >= '0' && json_peek parser <= '9' then
      json_error parser "leading zero in number"
  end
  else
    while (not (json_eof parser)) && json_peek parser >= '0' && json_peek parser <= '9' do
      parser.jp_pos <- parser.jp_pos + 1
    done;
  if parser.jp_pos = digit_start then begin
    if String.sub text start (min 3 (len - start)) = "NaN" then begin
      parser.jp_pos <- start + 3;
      number_wire nan
    end
    else if String.sub text start (min 8 (len - start)) = "Infinity" then begin
      parser.jp_pos <- start + 8;
      number_wire infinity
    end
    else if String.sub text start (min 9 (len - start)) = "-Infinity" then begin
      parser.jp_pos <- start + 9;
      number_wire neg_infinity
    end
    else json_error parser "invalid number"
  end
  else begin
    let floating = ref false in
    if (not (json_eof parser)) && json_peek parser = '.' then begin
      floating := true;
      parser.jp_pos <- parser.jp_pos + 1;
      let fraction_start = parser.jp_pos in
      while (not (json_eof parser)) && json_peek parser >= '0' && json_peek parser <= '9' do
        parser.jp_pos <- parser.jp_pos + 1
      done;
      if parser.jp_pos = fraction_start then json_error parser "invalid number fraction"
    end;
    if (not (json_eof parser)) && (json_peek parser = 'e' || json_peek parser = 'E') then begin
      floating := true;
      parser.jp_pos <- parser.jp_pos + 1;
      if json_peek parser = '+' || json_peek parser = '-' then
        parser.jp_pos <- parser.jp_pos + 1;
      let exponent_start = parser.jp_pos in
      while (not (json_eof parser)) && json_peek parser >= '0' && json_peek parser <= '9' do
        parser.jp_pos <- parser.jp_pos + 1
      done;
      if parser.jp_pos = exponent_start then json_error parser "invalid number exponent"
    end;
    let token = String.sub text start (parser.jp_pos - start) in
    if !floating then (
      match float_of_string_opt token with
      | Some value -> number_wire value
      | None -> json_error parser "invalid float")
    else
      (* Match the lexbuf reader's Yojson Int and Intlit cases. Tagged ~i
         values bypass the JSON number conversion and keep all 64 bits. *)
      match int_of_string_opt token with
      | Some value -> number_wire (Float.of_int value)
      | None -> transit_int_wire token
  end

let copy_read_context context =
  (Hashtbl.copy context.cache, context.next_cache_index)

let restore_read_context context (cache, next_index) =
  Hashtbl.clear context.cache;
  Hashtbl.iter (Hashtbl.add context.cache) cache;
  context.next_cache_index <- next_index

let array_tail_has_exactly_two_elements text start =
  (* [start] is just after the first array element. Count only top-level
     commas through the matching close; exactly one means the array has the
     two-element tagged-frame shape. This is a lexical lookahead only, so it
     has no Transit cache side effects. *)
  let len = String.length text in
  let depth = ref 1 in
  let commas = ref 0 in
  let i = ref start in
  let string_open = ref false in
  while !depth > 0 && !i < len && !commas < 2 do
    if !string_open then begin
      match text.[!i] with
      | '\\' -> i := min len (!i + 2)
      | '"' ->
          string_open := false;
          i := !i + 1
      | _ -> i := !i + 1
    end
    else begin
      match text.[!i] with
      | '"' ->
          string_open := true;
          i := !i + 1
      | '[' | '{' ->
          depth := !depth + 1;
          i := !i + 1
      | ']' | '}' ->
          depth := !depth - 1;
          i := !i + 1
      | ',' ->
          if !depth = 1 then commas := !commas + 1;
          i := !i + 1
      | _ -> i := !i + 1
    end
  done;
  !depth = 0 && !commas = 1

let rec parse_wire_value context parser =
  json_skip_ws parser;
  if json_eof parser then json_error parser "unexpected end of input";
  match json_peek parser with
  | '"' -> decode_tagged_wire_string context (parse_json_string parser)
  | '[' -> parse_wire_array context parser
  | '{' -> parse_wire_object context parser
  | 't' ->
      json_expect_literal parser "true";
      Wire.Bool true
  | 'f' ->
      json_expect_literal parser "false";
      Wire.Bool false
  | 'n' ->
      json_expect_literal parser "null";
      Wire.Nil
  | '-' | '0' .. '9' | 'N' | 'I' -> parse_json_number parser
  | _ -> json_error parser "invalid JSON value"

and parse_wire_plain_array context parser =
  (* The opening bracket is already consumed. *)
  json_skip_ws parser;
  if json_peek parser = ']' then begin
    parser.jp_pos <- parser.jp_pos + 1;
    Wire.Array []
  end
  else begin
    let[@tail_mod_cons] rec elements () =
      let value = parse_wire_value context parser in
      json_skip_ws parser;
      match json_peek parser with
      | ',' ->
          parser.jp_pos <- parser.jp_pos + 1;
          value :: elements ()
      | ']' ->
          parser.jp_pos <- parser.jp_pos + 1;
          [ value ]
      | _ -> json_error parser "expected array separator"
    in
    Wire.Array (elements ())
  end

and parse_wire_map_key_value context parser =
  json_skip_ws parser;
  if json_peek parser = '"' then decode_wire_map_key context (parse_json_string parser)
  else parse_wire_value context parser

and parse_wire_string_key_map context parser =
  (* The array marker [^ ] is already consumed. *)
  let[@tail_mod_cons] rec entries () =
    let key = parse_wire_map_key_value context parser in
    json_skip_ws parser;
    json_expect parser ',';
    let value = parse_wire_value context parser in
    json_skip_ws parser;
    match json_peek parser with
    | ',' ->
        parser.jp_pos <- parser.jp_pos + 1;
        (key, value) :: entries ()
    | ']' ->
        parser.jp_pos <- parser.jp_pos + 1;
        [ key, value ]
    | _ -> json_error parser "expected map separator"
  in
  Wire.Map (entries ())

and parse_wire_flat_map context parser =
  (* Used by ~#cmap: keys are regular transit values. *)
  json_skip_ws parser;
  if json_peek parser = ']' then begin
    parser.jp_pos <- parser.jp_pos + 1;
    Wire.Map []
  end
  else begin
    let[@tail_mod_cons] rec entries () =
      let key = parse_wire_value context parser in
      json_skip_ws parser;
      json_expect parser ',';
      let value = parse_wire_value context parser in
      json_skip_ws parser;
      match json_peek parser with
      | ',' ->
          parser.jp_pos <- parser.jp_pos + 1;
          (key, value) :: entries ()
      | ']' ->
          parser.jp_pos <- parser.jp_pos + 1;
          [ key, value ]
      | _ -> json_error parser "expected cmap separator"
    in
    Wire.Map (entries ())
  end

and parse_wire_tagged_array_value context parser tag =
  json_skip_ws parser;
  match tag, json_peek parser with
  | "~#set", '[' ->
      parser.jp_pos <- parser.jp_pos + 1;
      (match parse_wire_plain_array context parser with
       | Wire.Array values -> Wire.Set values
       | _ -> assert false)
  | "~#list", '[' ->
      parser.jp_pos <- parser.jp_pos + 1;
      (match parse_wire_plain_array context parser with
       | Wire.Array values -> Wire.List values
       | _ -> assert false)
  | "~#cmap", '[' ->
      parser.jp_pos <- parser.jp_pos + 1;
      parse_wire_flat_map context parser
  | _ ->
      Wire.Tagged (String.sub tag 2 (String.length tag - 2), parse_wire_value context parser)

and parse_wire_array context parser =
  json_expect parser '[';
  json_skip_ws parser;
  if json_peek parser = ']' then begin
    parser.jp_pos <- parser.jp_pos + 1;
    Wire.Array []
  end
  else if json_peek parser <> '"' then parse_wire_plain_array context parser
  else begin
    let after_open = parser.jp_pos in
    let first = parse_json_string parser in
    if first = "^ " then begin
      json_skip_ws parser;
      (match json_peek parser with
       | ']' ->
           parser.jp_pos <- parser.jp_pos + 1;
           Wire.Map []
       | ',' ->
           parser.jp_pos <- parser.jp_pos + 1;
           parse_wire_string_key_map context parser
       | _ -> json_error parser "expected map entries")
    end
    else if not (array_tail_has_exactly_two_elements parser.jp_text parser.jp_pos) then begin
      parser.jp_pos <- after_open;
      parse_wire_plain_array context parser
    end
    else begin
      let tagged_or_singleton =
        if first = "~#'" then Some `Singleton
        else Option.map (fun tag -> `Tagged tag) (wire_array_tag context first)
      in
      match tagged_or_singleton with
      | None ->
          parser.jp_pos <- after_open;
          parse_wire_plain_array context parser
      | Some kind ->
          json_skip_ws parser;
          json_expect parser ',';
          let result =
            match kind with
            | `Singleton -> parse_wire_value context parser
            | `Tagged tag -> parse_wire_tagged_array_value context parser tag
          in
          json_skip_ws parser;
          json_expect parser ']';
          result
    end
  end

and parse_wire_verbose_tagged_value context parser tag =
  json_skip_ws parser;
  match tag, json_peek parser with
  | "~#'", _ -> parse_wire_value context parser
  | "~#set", '[' ->
      parser.jp_pos <- parser.jp_pos + 1;
      (match parse_wire_plain_array context parser with
       | Wire.Array values -> Wire.Set values
       | _ -> assert false)
  | "~#list", '[' ->
      parser.jp_pos <- parser.jp_pos + 1;
      (match parse_wire_plain_array context parser with
       | Wire.Array values -> Wire.List values
       | _ -> assert false)
  | "~#cmap", '[' ->
      parser.jp_pos <- parser.jp_pos + 1;
      parse_wire_flat_map context parser
  | _ when String.length tag > 2 ->
      Wire.Tagged (String.sub tag 2 (String.length tag - 2), parse_wire_value context parser)
  | _ -> decode_error ("invalid Transit verbose tag: " ^ tag)

and parse_wire_object context parser =
  json_expect parser '{';
  json_skip_ws parser;
  if json_peek parser = '}' then begin
    parser.jp_pos <- parser.jp_pos + 1;
    Wire.Map []
  end
  else begin
    let object_start = parser.jp_pos in
    let snapshot = copy_read_context context in
    let first_key = parse_json_string parser in
    json_skip_ws parser;
    json_expect parser ':';
    let verbose_tag =
      if String.length first_key > 2
         && first_key.[0] = '~'
         && first_key.[1] = '#'
      then Some first_key
      else None
    in
    match verbose_tag with
    | Some tag ->
        let value = parse_wire_verbose_tagged_value context parser tag in
        json_skip_ws parser;
        if json_peek parser = '}' then begin
          parser.jp_pos <- parser.jp_pos + 1;
          value
        end
        else begin
          restore_read_context context snapshot;
          parser.jp_pos <- object_start;
          parse_wire_object_entries context parser
        end
    | None ->
        restore_read_context context snapshot;
        parser.jp_pos <- object_start;
        parse_wire_object_entries context parser
  end

and parse_wire_object_entries context parser =
  let[@tail_mod_cons] rec entries () =
    let key = parse_json_string parser in
    json_skip_ws parser;
    json_expect parser ':';
    let key = decode_wire_map_key context key in
    let value = parse_wire_value context parser in
    json_skip_ws parser;
    match json_peek parser with
    | ',' ->
        parser.jp_pos <- parser.jp_pos + 1;
        json_skip_ws parser;
        (key, value) :: entries ()
    | '}' ->
        parser.jp_pos <- parser.jp_pos + 1;
        [ key, value ]
    | _ -> json_error parser "expected object separator"
  in
  Wire.Map (entries ())

let wire_of_direct_string text =
  protect_decode (fun () ->
      let context = make_read_context () in
      let parser = { jp_text = text; jp_pos = 0 } in
      let value = parse_wire_value context parser in
      json_skip_ws parser;
      if not (json_eof parser) then json_error parser "trailing input";
      value)

let wire_of_lexbuf lexbuf =
  protect_decode (fun () ->
      Yojson.Safe.from_lexbuf (Yojson.Safe.init_lexer ()) lexbuf
      |> wire_of_yojson (make_read_context ()))

let wire_of_string = wire_of_direct_string


(* ---- deps/ui Wire.t adapter (was core/transit.ml) ---- *)

let rec of_transit (v : value) : Wire.t =
  match v with
  | Null -> Wire.Nil
  | Bool b -> Wire.Bool b
  | String s -> Wire.String s
  | Int n -> Wire.Int n
  | Int64 n -> Wire.Int64 n
  | Float f -> Wire.Float f
  | Binary s -> Wire.Binary s
  | Keyword s -> Wire.Keyword s
  | Symbol s -> Wire.Symbol s
  | Big_decimal s -> Wire.Big_decimal s
  | Big_int s -> Wire.Big_int s
  | Date ms -> Wire.Date_ms ms
  | Uuid s -> Wire.Uuid s
  | Uri s -> Wire.Uri s
  | Array xs -> Wire.Array (List.map of_transit xs)
  | List xs -> Wire.List (List.map of_transit xs)
  | Map kvs -> Wire.Map (List.map (fun (k, v) -> (of_transit k, of_transit v)) kvs)
  | Set xs -> Wire.Set (List.map of_transit xs)
  | Tagged (tag, rep) -> Wire.Tagged (tag, of_transit rep)

let rec to_transit (t : Wire.t) : value =
  match t with
  | Wire.Nil -> Null
  | Wire.Bool b -> Bool b
  | Wire.String s -> String s
  | Wire.Int n -> Int n
  | Wire.Int64 n -> Int64 n
  | Wire.Float f -> Float f
  | Wire.Binary s -> Binary s
  | Wire.Keyword s -> Keyword s
  | Wire.Symbol s -> Symbol s
  | Wire.Big_decimal s -> Big_decimal s
  | Wire.Big_int s -> Big_int s
  | Wire.Date_ms ms -> Date ms
  | Wire.Uuid s -> Uuid s
  | Wire.Uri s -> Uri s
  | Wire.Array xs -> Array (List.map to_transit xs)
  | Wire.List xs -> List (List.map to_transit xs)
  | Wire.Map kvs -> Map (List.map (fun (k, v) -> (to_transit k, to_transit v)) kvs)
  | Wire.Set xs -> Set (List.map to_transit xs)
  | Wire.Tagged (tag, rep) -> Tagged (tag, to_transit rep)

let of_string s = wire_of_string s

let of_lexbuf lexbuf = wire_of_lexbuf lexbuf

let to_string t = string_of_wire t
