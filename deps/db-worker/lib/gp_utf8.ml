let bom = Unicode.of_utf16_units [| 0xfeff |]

let strip_bom text =
  if String.starts_with ~prefix:bom text then
    String.sub text (String.length bom) (String.length text - String.length bom)
  else text

(* Mldoc offsets are UTF-8 bytes. Melange slices strings in UTF-16 units.
   Index the content once for the whole outline, including pre-blocks. *)
type source = { text : string; offset : int -> int }

let encode text = { text; offset = Unicode.utf8_byte_to_string_index text }

let slice source start ?end_ () =
  let first = source.offset (max 0 start) in
  let last =
    match end_ with
    | None -> String.length source.text
    | Some stop -> source.offset (max 0 stop)
  in
  if last <= first then "" else String.sub source.text first (last - first)
