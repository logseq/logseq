(* JWT payload decoding shared by auth-dependent UI and sync code.
   Decode locally rather than through window.atob: this module is shared by
   the browser bundle and native probes, where no browser global exists. *)

let atob text =
  let value = function
    | 'A' .. 'Z' as char -> Char.code char - Char.code 'A'
    | 'a' .. 'z' as char -> Char.code char - Char.code 'a' + 26
    | '0' .. '9' as char -> Char.code char - Char.code '0' + 52
    | '+' -> 62
    | '/' -> 63
    | char -> invalid_arg (Printf.sprintf "invalid base64 character: %C" char)
  in
  let len = String.length text in
  if len mod 4 <> 0 then invalid_arg "invalid base64 length";
  let output = Buffer.create ((len / 4) * 3) in
  let rec loop offset =
    if offset < len then begin
      let c0 = value text.[offset] in
      let c1 = value text.[offset + 1] in
      let has_c2 = not (Char.equal text.[offset + 2] '=') in
      let has_c3 = not (Char.equal text.[offset + 3] '=') in
      let c2 = if has_c2 then value text.[offset + 2] else 0 in
      let c3 = if has_c3 then value text.[offset + 3] else 0 in
      Buffer.add_char output (Char.chr ((c0 lsl 2) lor (c1 lsr 4)));
      if has_c2 then
        Buffer.add_char output
          (Char.chr (((c1 land 0x0f) lsl 4) lor (c2 lsr 2)));
      if has_c3 then
        Buffer.add_char output
          (Char.chr (((c2 land 0x03) lsl 6) lor c3));
      loop (offset + 4)
    end
  in
  loop 0;
  Buffer.contents output

let payload_json token =
  match String.split_on_char '.' token with
  | [ _; payload; _ ] ->
      let b64 =
        String.map
          (fun c -> match c with '-' -> '+' | '_' -> '/' | c -> c)
          payload
      in
      let pad =
        match String.length b64 mod 4 with
        | 2 -> "=="
        | 3 -> "="
        | _ -> ""
      in
      (try
         let payload = atob (b64 ^ pad) |> Bytes.of_string |> Moji.Utf8.decode in
         match payload with
         | Ok text -> Js.Json.decodeObject (Js.Json.parseExn (Ui_text.to_string text))
         | Error _ -> None
       with _ -> None)
  | _ -> None

let claim token name =
  match payload_json token with
  | Some object_ -> (
      match Js.Dict.get object_ name with
      | Some value -> Js.Json.decodeString value
      | None -> None)
  | None -> None

let claim_list token name =
  match payload_json token with
  | Some object_ -> (
      match Js.Dict.get object_ name with
      | Some value -> (
          match Js.Json.decodeArray value with
          | Some values ->
              List.filter_map Js.Json.decodeString (Array.to_list values)
          | None -> [])
      | None -> [])
  | None -> []
