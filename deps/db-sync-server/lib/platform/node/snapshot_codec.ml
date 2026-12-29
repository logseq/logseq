type row = int * string * string option

exception Invalid_snapshot of string

let invalid message = raise (Invalid_snapshot message)

let starts_with value prefix =
  String.length value >= String.length prefix
  && String.sub value 0 (String.length prefix) = prefix

let encode_transit_string value =
  if starts_with value "~" || starts_with value "^" || starts_with value "`" then "~" ^ value else value

let decode_transit_string value =
  if starts_with value "~" then String.sub value 1 (String.length value - 1) else value

let json_escape value =
  let output = Buffer.create (String.length value) in
  String.iter
    (function
      | '"' -> Buffer.add_string output "\\\""
      | '\\' -> Buffer.add_string output "\\\\"
      | '\b' -> Buffer.add_string output "\\b"
      | '\012' -> Buffer.add_string output "\\f"
      | '\n' -> Buffer.add_string output "\\n"
      | '\r' -> Buffer.add_string output "\\r"
      | '\t' -> Buffer.add_string output "\\t"
      | char when Char.code char < 0x20 -> Buffer.add_string output (Printf.sprintf "\\u%04x" (Char.code char))
      | char -> Buffer.add_char output char)
    value;
  Buffer.contents output

let json_string value = "\"" ^ json_escape value ^ "\""

let require_array value label =
  match Js.Json.decodeArray value with
  | Some values -> values
  | None -> invalid label

let require_string value label =
  match Js.Json.decodeString value with
  | Some text -> decode_transit_string text
  | None -> invalid label

let require_int value label =
  match Js.Json.decodeNumber value with
  | Some number when Float.equal number (Float.of_int (int_of_float number)) -> int_of_float number
  | _ -> invalid label

let row_of_json value =
  let values = require_array value "snapshot row must be [addr content addresses]" in
  if Array.length values <> 3 then invalid "snapshot row must be [addr content addresses]"
  else begin
    let addr = require_int values.(0) "snapshot row address must be an integer" in
    let content = require_string values.(1) "snapshot row content must be a string" in
    let addresses =
      match Js.Json.decodeString values.(2) with
      | Some value -> Some (decode_transit_string value)
      | None -> None
    in
    (addr, content, addresses)
  end

let decode_rows payload =
  payload
  |> Node_buffer.to_string
  |> Js.Json.parseExn
  |> fun json -> require_array json "snapshot frame payload must be a row array"
  |> Array.to_list
  |> List.map row_of_json

let encode_rows rows =
  let encode_row (addr, content, addresses) =
    "["
    ^ string_of_int addr
    ^ ","
    ^ json_string (encode_transit_string content)
    ^ ","
    ^ (match addresses with
       | Some value -> json_string (encode_transit_string value)
       | None -> "null")
    ^ "]"
  in
  rows
  |> List.map encode_row
  |> String.concat ","
  |> (fun rows -> "[" ^ rows ^ "]")
  |> Node_buffer.of_utf8_string

let parse_framed_body body =
  let total = Node_buffer.length body in
  let rec loop offset rows =
    if offset = total then rows
    else if total - offset < 4 then invalid "incomplete framed buffer"
    else begin
      let length = Node_buffer.read_uint32_be body offset in
      let next_offset = offset + 4 + length in
      if next_offset > total then invalid "incomplete framed buffer"
      else begin
        let payload = Node_buffer.subarray body (offset + 4) next_offset in
        loop next_offset (rows @ decode_rows payload)
      end
    end
  in
  loop 0 []
