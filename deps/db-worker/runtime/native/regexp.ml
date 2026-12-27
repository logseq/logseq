type t = Re.re

type re_match =
  { groups : string option array
  ; offset : int
  ; last : int }

(* JS \uXXXX escape -> literal UTF-8 bytes (Re.Pcre classes do not
   support \x escapes). Regex metacharacters stay backslash-escaped so
   they keep their literal meaning in both contexts. *)
let translate s =
  let n = String.length s in
  let b = Buffer.create n in
  let is_hex c =
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  in
  let hex_val i =
    let d c =
      if c >= '0' && c <= '9' then Char.code c - Char.code '0'
      else if c >= 'a' && c <= 'f' then Char.code c - Char.code 'a' + 10
      else Char.code c - Char.code 'A' + 10
    in
    (d s.[i] lsl 12) + (d s.[i + 1] lsl 8) + (d s.[i + 2] lsl 4) + d s.[i + 3]
  in
  let escape_at i =
    if i + 5 < n && s.[i] = '\\' && s.[i + 1] = 'u'
       && is_hex s.[i + 2] && is_hex s.[i + 3]
       && is_hex s.[i + 4] && is_hex s.[i + 5]
    then Some (hex_val (i + 2))
    else None
  in
  let literal i =
    match escape_at i with
    | Some first ->
        let second =
          if first >= 0xd800 && first <= 0xdbff then escape_at (i + 6)
          else None
        in
        let scalar =
          match Moji.Utf16.scalar ~first ~second with
          | Ok scalar -> scalar
          | Error _ -> invalid_arg "Regexp.compile: unpaired surrogate"
        in
        let text = Moji.Utf8.to_string (Moji.of_scalar scalar) in
        let quoted =
          if first < 0x80 && String.contains "[]\\^$.|?*+(){}-" text.[0]
          then "\\" ^ text else text
        in
        quoted, i + (if Option.is_some second then 12 else 6)
    | None ->
        let width =
          if s.[i] = '\\' && i + 1 < n then 2
          else Uchar.utf_decode_length (String.get_utf_8_uchar s i)
        in
        String.sub s i width, i + width
  in
  let multibyte text = Char.code text.[0] >= 0x80 in
  let character_class start =
    let negated = start + 1 < n && s.[start + 1] = '^' in
    let first = start + if negated then 2 else 1 in
    let ascii = Buffer.create 16 in
    let rec members i literals =
      if i >= n then raise Re.Pcre.Parse_error;
      match s.[i] with
      | ']' when i > first ->
          let body = Buffer.contents ascii in
          let cls = (if negated then "[^" else "[") ^ body ^ "]" in
          (match literals with
           | [] -> Buffer.add_string b cls
           | _ when negated -> raise Re.Pcre.Not_supported
           | _ ->
               let alternatives = if body = "" then literals else cls :: literals in
               Buffer.add_string b ("(?:" ^ String.concat "|" alternatives ^ ")"));
          i + 1
      | '[' when i + 1 < n && (s.[i + 1] = ':' || s.[i + 1] = '.') ->
          let stop =
            match String.index_from_opt s (i + 2) ']' with
            | Some j -> j + 1
            | None -> raise Re.Pcre.Parse_error
          in
          Buffer.add_substring ascii s i (stop - i);
          members stop literals
      | _ ->
          let text, next = literal i in
          if multibyte text then begin
            if (next + 1 < n && s.[next] = '-' && s.[next + 1] <> ']')
               || (i > first + 1 && s.[i - 1] = '-') then raise Re.Pcre.Not_supported;
            members next (text :: literals)
          end else begin
            Buffer.add_string ascii text;
            members next literals
          end
    in
    members first []
  in
  let rec loop i =
    if i < n then match s.[i] with
    | '[' -> loop (character_class i)
    | '.' ->
        (* Re consumes bytes. A wildcard must consume the complete UTF-8 sequence. *)
        Buffer.add_string b
          "(?:[\000-\009\011\012\014-\127]|[\xc2-\xdf][\x80-\xbf]|[\xe0-\xef][\x80-\xbf]{2}|[\xf0-\xf4][\x80-\xbf]{3})";
        loop (i + 1)
    | _ ->
        let text, next = literal i in
        if multibyte text && next < n && String.contains "?*+{" s.[next]
        then Buffer.add_string b ("(?:" ^ text ^ ")")
        else Buffer.add_string b text;
        loop next
  in
  loop 0;
  Buffer.contents b

(* cljs re-pattern is case-sensitive; (?i) maps to CASELESS. *)
let compile ?(caseless = false) s =
  Re.compile
    (Re.Pcre.re ~flags:(if caseless then [ `CASELESS ] else []) (translate s))

let test t s = Re.execp t s

let re_match_of_group g =
  let offset, last = Re.Group.offset g 0 in
  { groups = Array.init (Re.Group.nb_groups g) (Re.Group.get_opt g)
  ; offset
  ; last }

let exec ?(pos = 0) t s =
  Option.map re_match_of_group (Re.exec_opt ~pos t s)

let replace t ~f s =
  match Re.exec_opt t s with
  | None -> s
  | Some g ->
      let match_ = Re.Group.get g 0 in
      let nb = Re.Group.nb_groups g in
      let groups = Array.init nb (fun i -> Re.Group.get_opt g i) in
      let offset, stop = Re.Group.offset g 0 in
      let rep = f ~match_ ~groups ~offset ~input:s in
      String.sub s 0 offset
      ^ rep
      ^ String.sub s stop (String.length s - stop)

let replace_all t ~f s =
  let len = String.length s in
  let output = ref None in
  let rec loop pos =
    match Re.exec_opt ~pos t s with
    | None ->
        (match !output with
         | Some b -> Buffer.add_substring b s pos (len - pos)
         | None -> ())
    | Some g ->
        let m = re_match_of_group g in
        let match_ =
          match m.groups with [||] -> "" | xs -> Option.value ~default:"" xs.(0)
        in
        let replacement = f ~match_ ~groups:m.groups ~offset:m.offset ~input:s in
        (match !output with
         | Some b ->
             Buffer.add_substring b s pos (m.offset - pos);
             Buffer.add_string b replacement
         | None when not (String.equal replacement match_) ->
             let b = Buffer.create len in
             Buffer.add_substring b s 0 m.offset;
             Buffer.add_string b replacement;
             output := Some b
         | None -> ());
        if m.last = m.offset && m.last < len then begin
          let width = Uchar.utf_decode_length (String.get_utf_8_uchar s m.last) in
          (match !output with
           | Some b -> Buffer.add_substring b s m.last width
           | None -> ());
          loop (m.last + width)
        end else if m.last > m.offset then loop m.last
  in
  loop 0;
  match !output with
  | Some b -> Buffer.contents b
  | None -> s
