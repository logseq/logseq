type t = Re.re

type re_match =
  { groups : string option array
  ; offset : int
  ; last : int }

let alternatives parts = "(?:" ^ String.concat "|" parts ^ ")"

(* UTF-8 sorts by scalar value. Split a fixed-width interval at its first
   differing byte, sharing the prefix instead of enumerating code points. *)
let utf8_interval first last =
  let encode cp = Moji.of_scalar (Uchar.of_int cp) |> Moji.Utf8.to_string in
  let lo = encode first and hi = encode last in
  let n = String.length lo in
  let byte a b = if a = b then String.make 1 a else Printf.sprintf "[%c-%c]" a b in
  let rec emit i lower upper =
    if i = n then ""
    else
      let a = if lower then lo.[i] else '\x80' in
      let b = if upper then hi.[i] else '\xbf' in
      if a = b then byte a b ^ emit (i + 1) lower upper
      else if i + 1 = n || (not lower && not upper) then
        byte a b ^ emit (i + 1) false false
      else
        let middle =
          if Char.code b - Char.code a <= 1 then []
          else [byte (Char.chr (Char.code a + 1)) (Char.chr (Char.code b - 1))
                ^ emit (i + 1) false false]
        in
        alternatives ([byte a a ^ emit (i + 1) lower false] @ middle
                      @ [byte b b ^ emit (i + 1) false upper])
  in
  emit 0 true true

let non_ascii_ranges ~negated ranges =
  let rec complement start = function
    | [] -> if start <= 0x10ffff then [start, 0x10ffff] else []
    | (a, b) :: rest ->
        let tail = complement (max start (b + 1)) rest in
        if start < a then (start, a - 1) :: tail else tail
  in
  let ranges = if negated then complement 0x80 (List.sort compare ranges) else ranges in
  List.concat_map (fun (a, b) ->
    List.filter_map (fun (lo, hi) ->
      let first = max a lo and last = min b hi in
      if first > last then None else Some (utf8_interval first last))
      [0x80, 0x7ff; 0x800, 0xd7ff; 0xe000, 0xffff; 0x10000, 0x10ffff])
    ranges

let dot =
  alternatives ("[\000-\009\011\012\014-\127]" ::
                non_ascii_ranges ~negated:true [0x2028, 0x2029])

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
    | None when s.[i] = '\\' && i + 1 < n && Char.code s.[i + 1] >= 0x80 ->
        let width = Uchar.utf_decode_length (String.get_utf_8_uchar s (i + 1)) in
        String.sub s (i + 1) width, i + 1 + width
    | None ->
        let width =
          if s.[i] = '\\' && i + 1 < n then 2
          else Uchar.utf_decode_length (String.get_utf_8_uchar s i)
        in
        String.sub s i width, i + width
  in
  let multibyte text = Char.code text.[0] >= 0x80 in
  let shorthand = function
    | "\\w" -> Some "A-Za-z0-9_"
    | "\\W" -> Some "\000-/:-@\\[-\\^\x60\\{-\x7f"
    | "\\D" -> Some "\000-/:-\x7f"
    | "\\S" -> Some "\000-\008\014-\031!-\x7f"
    | _ -> None
  in
  let character_class start =
    let negated = start + 1 < n && s.[start + 1] = '^' in
    let first = start + if negated then 2 else 1 in
    let ascii = Buffer.create 16 in
    let scalar text = Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar text 0)) in
    let includes_wide = ref false in
    let is_set text = List.mem text ["\\w"; "\\W"; "\\s"; "\\S"; "\\d"; "\\D"] in
    let rec members i ranges =
      if i >= n then raise Re.Pcre.Parse_error;
      match s.[i] with
      | ']' when i > first ->
          let body = Buffer.contents ascii in
          let wide = non_ascii_ranges ~negated (if !includes_wide then [0x80, 0x10ffff] else ranges) in
          let parts =
            if negated then ("[^\x80-\xff" ^ body ^ "]") :: wide
            else if body = "" then wide
            else ("[" ^ body ^ "]") :: wide
          in
          Buffer.add_string b (alternatives parts);
          i + 1
      | '[' when i + 1 < n && (s.[i + 1] = ':' || s.[i + 1] = '.') ->
          let stop =
            match String.index_from_opt s (i + 2) ']' with
            | Some j -> j + 1
            | None -> raise Re.Pcre.Parse_error
          in
          Buffer.add_substring ascii s i (stop - i);
          members stop ranges
      | _ ->
          let text, next = literal i in
          if List.mem text ["\\W"; "\\D"; "\\S"] then includes_wide := true;
          if next + 1 < n && s.[next] = '-' && s.[next + 1] <> ']'
             && not (is_set text || is_set (fst (literal (next + 1)))) then begin
            let last, stop = literal (next + 1) in
            if multibyte last then begin
              let lo = scalar text and hi = scalar last in
              if hi < lo then raise Re.Pcre.Parse_error;
              if lo < 0x80 then Buffer.add_string ascii (text ^ "-\x7f");
              members stop ((lo, hi) :: ranges)
            end else begin
              if multibyte text then raise Re.Pcre.Parse_error;
              Buffer.add_string ascii (text ^ "-" ^ last);
              members stop ranges
            end
          end else if multibyte text then begin
            let cp = scalar text in
            members next ((cp, cp) :: ranges)
          end else begin
            if text = "]" || text = "^" || text = "-" then Buffer.add_char ascii '\\';
            Buffer.add_string ascii (Option.value (shorthand text) ~default:text);
            members next ranges
          end
    in
    members first []
  in
  let rec loop i =
    if i < n then match s.[i] with
    | '\\' when i + 1 < n && s.[i + 1] = 'Q' ->
        let rec quoted j =
          if j + 1 >= n then raise Re.Pcre.Parse_error
          else if s.[j] <> '\\' then quoted (j + 1)
          else if s.[j + 1] = 'E' then j + 2
          else quoted (j + 2)
        in
        let stop = quoted (i + 2) in
        Buffer.add_substring b s i (stop - i);
        loop stop
    | '[' -> loop (character_class i)
    | '.' ->
        Buffer.add_string b dot;
        loop (i + 1)
    | _ ->
        let text, next = literal i in
        (match shorthand text with
         | Some body ->
             let wide = if text = "\\w" then [] else non_ascii_ranges ~negated:true [] in
             Buffer.add_string b (alternatives (("[" ^ body ^ "]") :: wide))
         | None when multibyte text && next < n && String.contains "?*+{" s.[next] ->
             Buffer.add_string b ("(?:" ^ text ^ ")")
         | None -> Buffer.add_string b text);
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
