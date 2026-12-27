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
  let add_literal ~in_class ~next literal =
    if not in_class && String.length literal > 1 && next < n
       && String.contains "?*+{" s.[next]
    then Buffer.add_string b ("(?:" ^ literal ^ ")")
    else Buffer.add_string b literal
  in
  let rec loop in_class i =
    if i < n then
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
          if first < 0x80 && String.contains "[]\\^$.|?*+(){}" (Char.chr first)
          then Buffer.add_char b '\\';
          let next = i + if Option.is_some second then 12 else 6 in
          add_literal ~in_class ~next (Moji.Utf8.to_string (Moji.of_scalar scalar));
          loop in_class next
      | None when Char.code s.[i] >= 0x80 ->
          let width = Uchar.utf_decode_length (String.get_utf_8_uchar s i) in
          add_literal ~in_class ~next:(i + width) (String.sub s i width);
          loop in_class (i + width)
      | None ->
          let width = if s.[i] = '\\' && i + 1 < n then 2 else 1 in
          Buffer.add_substring b s i width;
          let in_class = match s.[i] with '[' -> true | ']' -> false | _ -> in_class in
          loop in_class (i + width)
  in
  loop false 0;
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
