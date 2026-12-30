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

module Make (Host : sig
  val of_string_lossy : string -> t
  val to_string : t -> string
  val decode : string -> (t, error) result
end) = struct
  let lowercase_source_range s =
    Host.of_string_lossy s |> Case.lowercase_mapped |> source_range

  let search_mapped ~remove_accents s =
    let mapped = Host.of_string_lossy s |> Case.lowercase_mapped |> Case.normalize_mapped NFKC in
    let mapped = if remove_accents then Case.remove_accents_mapped mapped else mapped in
    Host.to_string (Case.output mapped), source_range mapped

  let of_utf16_units units = Utf16.of_units_lossy units |> Host.to_string

  (* Packed bytes only, never Transit text. *)
  let decode_utf8_strict s =
    match Host.decode s with
    | Ok text -> Some (Host.to_string text)
    | Error _ -> None

  let decode_utf8 s =
    match decode_utf8_strict s with
    | Some text -> text
    | None -> invalid_arg "invalid UTF-8 payload"
end

let truncate_utf8 ?(max_units = max_int) ~max_bytes text =
  let limit metric n = length_of_int metric (max 0 n) |> Result.get_ok in
  truncate ~max_bytes:(limit Bytes max_bytes) ~max_units:(limit Units max_units) text
