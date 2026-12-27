(* Port of npm `sanitize-filename`: removes
   illegal chars (slash, question mark, angle brackets, backslash, colon,
   star, pipe, quote), control chars, leading dots, windows reserved names
   and trailing dot-space sequences. *)

let illegal_re = Regexp.compile "[/\\?<>\\\\:\\*\\|\"]"
let control_re =
  (* Native Re classes match bytes, so match C1 controls as whole literals. *)
  let c1 = List.init 32 (fun i -> Unicode.of_utf16_units [|0x80 + i|]) in
  Regexp.compile (String.concat "|" ("[\\u0000-\\u001f]" :: c1))
let reserved_re = Regexp.compile "^\\.+$"
(* npm windowsReservedRe = /.../i *)
let windows_reserved_re =
  Regexp.compile ~caseless:true "^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\\..*)?$"
let windows_trailing_re = Regexp.compile "[\\. ]+$"

let sanitize ?(replacement : string = "") (input : string) : string =
  let s = Regexp.replace_all illegal_re ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> replacement) input in
  let s = Regexp.replace_all control_re ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> replacement) s in
  let s = if Regexp.test reserved_re s then replacement else s in
  let s = if Regexp.test windows_reserved_re s then s ^ replacement else s in
  let s = Regexp.replace_all windows_trailing_re ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> replacement) s in
  Worker_text.truncate_utf8 ~max_bytes:255 s

let of_string (s : string) : string = sanitize s
