let lowercase_nfc value =
  Moji.Utf16.of_js_string value |> Result.get_ok
  |> Moji.Case.lowercase |> Moji.Normalize.apply NFC |> Moji.Utf16.to_js_string

(* Persisted keys use the Node worker's Unicode version, which can differ
   from the Moji tables used for local sorting. *)
let lookup_name value =
  String.trim value |> Js.String.toLowerCase |> Js.String.normalize ~form:`NFC
