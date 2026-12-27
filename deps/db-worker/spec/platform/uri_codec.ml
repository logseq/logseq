(* js/encodeURIComponent: everything except unreserved marks is
   UTF-8 %-escaped. *)
let encode_component s =
  let unreserved c =
    (c >= 'A' && c <= 'Z')
    || (c >= 'a' && c <= 'z')
    || (c >= '0' && c <= '9')
    || List.mem c [ '-'; '_'; '.'; '!'; '~'; '*'; '\''; '('; ')' ]
  in
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
       if unreserved c then Buffer.add_char b c
       else Buffer.add_string b (Printf.sprintf "%%%02X" (Char.code c)))
    (Unicode.encode_utf8 s);
  Buffer.contents b

(* js/decodeURIComponent: %XX sequences are UTF-8 code units; malformed
   percent escapes or invalid UTF-8 raise a URIError, mapped to [None]. *)
let decode_bytes s =
  let hex c =
    match c with
    | '0' .. '9' -> Some (Char.code c - Char.code '0')
    | 'a' .. 'f' -> Some (Char.code c - Char.code 'a' + 10)
    | 'A' .. 'F' -> Some (Char.code c - Char.code 'A' + 10)
    | _ -> None
  in
  let n = String.length s in
  let b = Buffer.create n in
  let rec loop i =
    if i >= n then Some ()
    else
      match s.[i] with
      | '%' ->
          if i + 2 < n then
            (match hex s.[i + 1], hex s.[i + 2] with
             | Some h1, Some h2 ->
                 Buffer.add_char b (Char.chr ((h1 * 16) + h2));
                 loop (i + 3)
             | _ -> None)
          else None
      | c ->
          Buffer.add_char b c;
          loop (i + 1)
  in
  match loop 0 with
  | None -> None
  | Some () ->
      Unicode.decode_utf8_strict (Buffer.contents b)

let decode_component s =
  match Unicode.encode_utf8 s with
  | s -> decode_bytes s
  | exception Invalid_argument _ -> None
