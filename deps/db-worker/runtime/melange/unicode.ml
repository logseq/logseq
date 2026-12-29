external normalize_ : string -> string -> string = "normalize" [@@mel.send]

let nfc s = normalize_ s "NFC"
let nfkc s = normalize_ s "NFKC"
let nfd s = normalize_ s "NFD"
let lowercase s = Js.String.toLowerCase s
let uppercase s = Js.String.toUpperCase s
let trim s = Js.String.trim s
external trim_start : string -> string = "trimStart" [@@mel.send]
external trim_end : string -> string = "trimEnd" [@@mel.send]
let triml s = trim_start s
let trimr s = trim_end s

(* cljs clojure.string/capitalize — first char toUpperCase, rest
   toLowerCase. *)
let capitalize s =
  let n = Js.String.length s in
  if n = 0 then s
  else
    let width = match Js.String.codePointAt ~index:0 s with
      | Some cp when cp > 0xffff -> 2
      | _ -> 1 in
    uppercase (String.sub s 0 width) ^ lowercase (String.sub s width (n - width))

(* JS String.length — UTF-16 code units natively. *)
let js_length s = Js.String.length s

let utf8_byte_to_string_index s =
  if String.for_all (fun c -> Char.code c < 0x80) s then min (String.length s)
  else
    let open Moji in
    let index = Index.create (Utf16.of_js_string_lossy s) in
    fun pos ->
      let byte = offset_of_int Bytes pos |> Result.get_ok in
      match Index.convert ~src:Bytes ~dst:Units index byte with
      | Ok unit_offset -> offset_to_int unit_offset
      | Error Out_of_bounds -> String.length s
      | Error _ -> invalid_arg "Expected a UTF-8 scalar boundary"

let utf16_units s =
  Array.init (Js.String.length s) (fun index ->
      int_of_float (Js.String.charCodeAt ~index s))

let of_utf16_units units =
  Moji.Utf16.of_units_lossy units |> Moji.Utf16.to_js_string

let search_mapped ~remove_accents s =
  let key, project = Unicode_common.search_mapped ~remove_accents (Moji.Utf16.of_js_string_lossy s) in
  Moji.Utf16.to_js_string key, project

let lowercase_source_range s =
  Unicode_common.lowercase_source_range (Moji.Utf16.of_js_string_lossy s)

(* JS subs on UTF-16 units. *)
let js_sub s start end_ = Js.String.substring ~start ~end_ s

let encode_utf8 s =
  match Moji.Utf16.of_js_string s with
  | Ok text -> Moji.Utf8.encode text |> Bytes.to_string
  | Error _ -> invalid_arg "invalid UTF-16 text"

let decode_utf8_strict s =
  match Moji.Utf8.decode (Bytes.of_string s) with
  | Ok text -> Some (Moji.Utf16.to_js_string text)
  | Error _ -> None

let decode_utf8 s =
  match decode_utf8_strict s with
  | Some text -> text
  | None -> invalid_arg "invalid UTF-8 payload"

let utf8_length s =
  Moji.Utf16.of_js_string_lossy s |> Moji.measure Bytes |> Moji.length_to_int

let truncate_utf8 ?max_units ~max_bytes s =
  let clipped =
    Moji.Utf16.of_js_string_lossy s
    |> Unicode_common.truncate_utf8 ?max_units ~max_bytes
    |> Moji.Utf16.to_js_string
  in
  (* Keep raw JS units, including unpaired surrogates. *)
  String.sub s 0 (String.length clipped)
