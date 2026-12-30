open Moji

let source_range mapped =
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

let lowercase_source_range text = source_range (Case.lowercase_mapped text)

let search_mapped ~remove_accents text =
  let mapped = Case.lowercase_mapped text |> Case.normalize_mapped NFKC in
  let mapped = if remove_accents then Case.remove_accents_mapped mapped else mapped in
  Case.output mapped, source_range mapped

let truncate_utf8 ?(max_units = max_int) ~max_bytes text =
  let limit metric n = length_of_int metric (max 0 n) |> Result.get_ok in
  truncate ~max_bytes:(limit Bytes max_bytes) ~max_units:(limit Units max_units) text
