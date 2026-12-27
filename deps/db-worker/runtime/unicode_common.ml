open Moji

let lowercase_source_range text =
  let mapped = Case.lowercase_mapped text in
  let offset i = Result.get_ok (offset_of_int Units i) in
  fun (first, last) ->
    let output_span =
      Case.output_span ~start:(offset first) ~stop:(offset last) |> Result.get_ok
    in
    let start, stop =
      Case.project_to_source ~mode:Cover Units mapped ~output_span
      |> Result.get_ok |> Case.source_offsets
    in
    offset_to_int start, offset_to_int stop

let truncate_utf8 ?(max_units = max_int) ~max_bytes text =
  let limit metric n = length_of_int metric (max 0 n) |> Result.get_ok in
  truncate ~max_bytes:(limit Bytes max_bytes) ~max_units:(limit Units max_units) text
