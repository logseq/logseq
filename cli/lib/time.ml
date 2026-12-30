type span = float
type date = Js.Date.t

let finite value =
  match classify_float value with FP_nan | FP_infinite -> false | _ -> true

let invalid_time () = invalid_arg "invalid POSIX timestamp"
let invalid_span () = invalid_arg "invalid POSIX time span"

let time_of_epoch_ms_float ms =
  if finite ms then
    let time = Js.Date.fromFloat ms in
    if finite (Js.Date.getTime time) then time else invalid_time ()
  else invalid_time ()

let now () = Js.Date.make ()
let epoch = time_of_epoch_ms_float 0.
let max_time = time_of_epoch_ms_float 8_640_000_000_000_000.
let time_of_epoch_ms ms = time_of_epoch_ms_float (Int64.to_float ms)
let time_to_epoch_ms time = Int64.of_float (Js.Date.getTime time)
let time_to_epoch_seconds time = Int64.of_float (Js.Date.getTime time /. 1000.)
let time_to_epoch_seconds_float time = Js.Date.getTime time /. 1000.

let compare_time left right =
  Float.compare (Js.Date.getTime left) (Js.Date.getTime right)

let span_of_ms ms =
  let span = Int64.to_float ms in
  if finite span then span else invalid_span ()

let span_to_ms span = Int64.of_float span
let zero_span = 0.
let compare_span = Float.compare
let add_span_value left right = left +. right

let add_span time span =
  let ms = Js.Date.getTime time +. span in
  if finite ms then Some (Js.Date.fromFloat ms) else None

let local_date time =
  ( int_of_float (Js.Date.getFullYear time),
    int_of_float (Js.Date.getMonth time) + 1,
    int_of_float (Js.Date.getDate time) )

let utc_date_time time =
  ( int_of_float (Js.Date.getUTCFullYear time),
    int_of_float (Js.Date.getUTCMonth time) + 1,
    int_of_float (Js.Date.getUTCDate time),
    int_of_float (Js.Date.getUTCHours time),
    int_of_float (Js.Date.getUTCMinutes time),
    int_of_float (Js.Date.getUTCSeconds time) )

let repeat_units =
  [ "min", "minute"; "h", "hour"; "d", "day"; "w", "week"; "m", "month"; "y", "year" ]

let repeat_types = [ "++", "double-plus"; ".+", "dotted-plus"; "+", "plus" ]

let parse_repeat_interval text =
  let prefix = List.find_opt (fun (prefix, _) -> String.starts_with ~prefix text) repeat_types in
  let start = match prefix with None -> 0 | Some (symbol, _) -> String.length symbol in
  let matches (suffix, _) = String.ends_with ~suffix text in
  match List.find_opt matches repeat_units with
  | None -> None
  | Some (suffix, unit_name) ->
      let digits = String.sub text start (String.length text - start - String.length suffix) in
      if not (String.for_all (function '0' .. '9' -> true | _ -> false) digits)
      then None
      else
        match int_of_string_opt digits with
        | Some frequency when frequency > 0 -> Some (prefix, frequency, unit_name)
        | _ -> None

(* CLI date-only inputs use UTC midnight. File graph imports use local
   midnight or a time of day. Display and range filters must agree. *)
let task_date ms =
  let time = time_of_epoch_ms ms in
  if Int64.rem ms 86_400_000L = 0L then
    let year, month, day, _, _, _ = utc_date_time time in
    year, month, day
  else local_date time

let non_negative_diff ~start_time ~end_time =
  max 0. (Js.Date.getTime end_time -. Js.Date.getTime start_time)

let avg_span span count =
  if count <= 0 then zero_span else span /. float_of_int count

let rfc3339_millis time = Js.Date.toISOString time

let valid_parsed_ms ms =
  try Some (time_of_epoch_ms_float ms) with Invalid_argument _ -> None

let parse_date_as_utc text =
  if String.length text = 10 && text.[4] = '-' && text.[7] = '-' then
    Option.bind
      (valid_parsed_ms (Js.Date.parseAsFloat (text ^ "T00:00:00Z")))
      (fun time ->
        if String.starts_with ~prefix:text (rfc3339_millis time) then Some time
        else None)
  else None

let parse_rfc3339 text =
  let valid_shape =
    String.length text >= 20
    && text.[4] = '-'
    && text.[7] = '-'
    && (text.[10] = 'T' || text.[10] = 't')
    && text.[13] = ':'
    && text.[16] = ':'
  in
  if valid_shape then
    Option.bind
      (parse_date_as_utc (String.sub text 0 10))
      (fun _ -> valid_parsed_ms (Js.Date.parseAsFloat text))
  else None

let max_epoch_ms = 8_640_000_000_000_000L

let parse_epoch_ms text =
  let negative = String.starts_with ~prefix:"-" text in
  let magnitude =
    if negative then String.sub text 1 (String.length text - 1) else text
  in
  let double_signed =
    negative
    && String.length magnitude > 0
    && (magnitude.[0] = '+' || magnitude.[0] = '-')
  in
  if double_signed then None
  else
    Option.bind
      (Cli_primitive.parse_nonnegative_int64 ~min:0L ~max:max_epoch_ms magnitude)
      (fun ms ->
        valid_parsed_ms (Int64.to_float (if negative then Int64.neg ms else ms)))

let parse_time text =
  let text = String.trim text in
  if text = "" then None
  else
    match parse_rfc3339 text with
    | Some _ as time -> time
    | None -> (
        match parse_epoch_ms text with
        | Some _ as time -> time
        | None -> parse_date_as_utc text)
