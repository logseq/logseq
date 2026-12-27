let hex_val c =
  match c with
  | '0' .. '9' -> Char.code c - Char.code '0'
  | 'a' .. 'f' -> Char.code c - Char.code 'a' + 10
  | 'A' .. 'F' -> Char.code c - Char.code 'A' + 10
  | _ -> -1

let decode_component text =
  try
    let s = Unicode.encode_utf8 text in
    let n = String.length s in
    let buf = Buffer.create n in
    let rec loop i =
      if i = n then Some (Unicode.decode_utf8_strict (Buffer.contents buf))
      else if s.[i] <> '%' then begin
        Buffer.add_char buf s.[i];
        loop (i + 1)
      end else if i + 2 >= n then None
      else
        let hi = hex_val s.[i + 1] and lo = hex_val s.[i + 2] in
        if hi < 0 || lo < 0 then None
        else begin
          Buffer.add_char buf (Char.chr ((hi lsl 4) lor lo));
          loop (i + 3)
        end
    in
    loop 0
  with Invalid_argument _ -> None

let encode ~unescaped text =
  let s = Unicode.encode_utf8 text in
  let buf = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      if unescaped c then Buffer.add_char buf c
      else Buffer.add_string buf (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents buf

let encoded_scalar =
  Regexp.compile ~caseless:true
    "%[0-7][0-9a-f]|%[cd][0-9a-f]%[89ab][0-9a-f]|%e[0-9a-f](?:%[89ab][0-9a-f]){2}|%f[0-4](?:%[89ab][0-9a-f]){3}"

let decode_escapes (pathname : string) : string =
  Regexp.replace_all encoded_scalar
    ~f:(fun ~match_:encoded ~groups:_ ~offset:_ ~input:_ ->
      match decode_component encoded with
      | Some decoded -> decoded
      | None -> encoded)
    pathname
