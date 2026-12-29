let take text columns =
  let max_columns = Moji.column_length (max 0 columns) |> Result.get_ok in
  Moji.truncate ~max_columns text |> Moji.Utf16.to_js_string

let width value =
  let text = Moji.Utf16.of_js_string_lossy value in
  (* Moji exposes column budgets, not a width metric. Find the smallest
     budget that keeps the whole string. *)
  let rec search low high =
    if low = high then low
    else
      let mid = low + ((high - low) / 2) in
      if String.length (take text mid) = String.length value then search low mid
      else search (mid + 1) high
  in
  search 0 (2 * String.length value)

let ellipsis = Cli_platform.Symbols.ellipsis

let truncate value max_width =
  let max_width = max 1 max_width in
  let text = Moji.Utf16.of_js_string_lossy value in
  let prefix = take text max_width in
  if String.length prefix = String.length value then prefix
  else take text (max_width - width ellipsis) ^ ellipsis
