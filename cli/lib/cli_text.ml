let lookup_name value =
  String.trim value |> Moji.Utf16.of_js_string |> Result.get_ok
  |> Moji.Case.lowercase |> Moji.Normalize.apply NFC |> Moji.Utf16.to_js_string
