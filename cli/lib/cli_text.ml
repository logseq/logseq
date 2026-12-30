let title_sort_key value =
  Moji.Utf16.of_js_string_lossy value
  |> Moji.Case.lowercase |> Moji.Normalize.apply NFC |> Moji.Utf16.to_js_string

(* Persisted keys use the Node worker's Unicode version, which can differ
   from the Moji tables used for local sorting. *)
let lookup_name value =
  String.trim value |> Js.String.toLowerCase |> Js.String.normalize ~form:`NFC

let take_columns text columns =
  let max_columns = Moji.column_length (max 0 columns) |> Result.get_ok in
  Moji.truncate ~max_columns text

let display_width value =
  let text = Moji.Utf16.of_js_string_lossy value in
  (* Moji exposes column budgets, not a width metric. Find the smallest
     budget that keeps the whole string. *)
  let rec search low high =
    if low = high then low
    else
      let mid = low + ((high - low) / 2) in
      if Moji.equal (take_columns text mid) text then search low mid
      else search (mid + 1) high
  in
  search 0 (2 * String.length value)

let truncate_columns ~ellipsis value max_width =
  let max_width = max 1 max_width in
  let text = Moji.Utf16.of_js_string_lossy value in
  let prefix = take_columns text max_width in
  if Moji.equal prefix text then Moji.Utf16.to_js_string text
  else
    let kept = take_columns text (max_width - display_width ellipsis) in
    Moji.Utf16.to_js_string kept ^ ellipsis
