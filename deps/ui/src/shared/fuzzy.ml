(* Keep UTF-8 at the scoring boundary: the match loop compares scalars
   and uses byte offsets for substring bonuses on both platforms. *)
let utf8_bytes text =
  if String.for_all (fun c -> Char.code c < 0x80) text then text
  else Ui_unicode.of_string_lossy text |> Moji.Utf8.encode |> Bytes.unsafe_to_string

let hanzi_initials text =
  let result = Buffer.create (String.length text) in
  let word_start = ref true in
  Moji.iter (fun scalar ->
    let cp = Uchar.to_int scalar in
    if (cp >= 0x3400 && cp <= 0x4dbf) || (cp >= 0x4e00 && cp <= 0x9fff) then begin
      let initial = Pinyin_data.initials.[cp - 0x3400] in
      if initial = '.' then Buffer.add_string result (Ui_unicode.to_string (Moji.of_scalar scalar))
      else Buffer.add_char result initial;
      word_start := true
    end else if cp = 0x20 then word_start := true
    else if (cp >= 0x41 && cp <= 0x5a) || (cp >= 0x61 && cp <= 0x7a)
         || (cp >= 0x30 && cp <= 0x39) then begin
      if !word_start then Buffer.add_char result (Char.lowercase_ascii (Char.chr cp));
      word_start := false
    end
  ) (Ui_unicode.of_string_lossy text);
  Buffer.contents result

(* The old search tables mapped each scalar independently, without
   reordering marks across scalars or applying contextual sigma rules. *)
let map_non_ascii transform ascii s =
  if String.for_all (fun c -> Char.code c < 0x80) s then String.map ascii s
  else
    let b = Buffer.create (String.length s) in
    Moji.iter (fun scalar ->
      if Uchar.to_int scalar < 0x80 then Buffer.add_char b (ascii (Uchar.to_char scalar))
      else Moji.of_scalar scalar |> transform |> Moji.Utf8.encode |> Buffer.add_bytes b)
      (Ui_unicode.of_utf8 s);
    Buffer.contents b

let nfkd = map_non_ascii (Moji.Normalize.apply NFKD) Fun.id

let lowercase s =
  let r = map_non_ascii Moji.Case.lowercase Char.lowercase_ascii s in
  let n = String.length r in
  if n >= 2 && Char.code r.[n - 2] = 0xCF && Char.code r.[n - 1] = 0x83 then begin
    let b = Bytes.of_string r in
    Bytes.set b (n - 1) '\x82';
    Bytes.unsafe_to_string b
  end else r

let lowercase_host s =
  utf8_bytes s |> lowercase |> Ui_unicode.of_utf8 |> Ui_unicode.to_string

let strip_combining s =
  let n = String.length s in
  let rec next_mark i =
    if i + 1 >= n then n
    else if Char.code s.[i] = 0xCC && Char.code s.[i + 1] land 0xC0 = 0x80 then i
    else next_mark (i + 1)
  in
  let first = next_mark 0 in
  if first = n then s
  else
    let b = Buffer.create n in
    let rec copy start mark =
      Buffer.add_substring b s start (mark - start);
      if mark = n then Buffer.contents b
      else copy (mark + 2) (next_mark (mark + 2))
    in
    copy 0 first

let clean_str s =
  let s = lowercase s in
  let removable = function
    | '[' | ']' | ' ' | '\\' | '/' | '_' | '(' | ')' -> true
    | _ -> false
  in
  if not (String.exists removable s) then s
  else begin
    let b = Buffer.create (String.length s) in
    let i = ref 0 in
    while !i < String.length s do
      if not (removable s.[!i]) then Buffer.add_char b s.[!i];
      incr i
    done;
    Buffer.contents b
  end

let search_normalize s = strip_combining (nfkd s)

let max_string_length = 1000.0

let str_len_distance s1 s2 =
  let length text = String.fold_left (fun count c ->
      if Char.code c land 0xC0 = 0x80 then count else count + 1) 0 text in
  let c1 = float_of_int (length s1) in
  let c2 = float_of_int (length s2) in
  let maxed = Float.max c1 c2 in
  if maxed = 0.0 then 1.0
  else
    let mined = Float.min c1 c2 in
    1.0 -. (maxed -. mined) /. maxed

let starts_with s prefix =
  let n = String.length prefix in
  if String.length s < n then false
  else
    let rec loop i =
      i = n || (String.unsafe_get s i = String.unsafe_get prefix i && loop (i + 1))
    in
    loop 0

let index_of s sub =
  let n = String.length s and m = String.length sub in
  if m = 0 then Some 0
  else
    let first = String.unsafe_get sub 0 in
    let rec match_rest i j =
      j = m
      || (String.unsafe_get s (i + j) = String.unsafe_get sub j
          && match_rest i (j + 1))
    in
    let rec scan i =
      if i + m > n then None
      else if String.unsafe_get s i <> first then scan (i + 1)
      else if match_rest i 1 then Some i
      else scan (i + 1)
    in
    scan 0

let prepare text = search_normalize (clean_str (utf8_bytes text))

let score_prepared query original_s =
  let qlen = String.length query and slen = String.length original_s in
  let rec loop qi si mult score' =
    if qi >= qlen then
      score'
      +. str_len_distance query original_s
      +. (if starts_with original_s query then max_string_length +. 10.
          else if index_of original_s query <> None then max_string_length
          else 0.)
      +. if si >= slen then 1.0 else 0.0
    else if si >= slen then 0.0
    else
      let query_char = String.get_utf_8_uchar query qi in
      let text_char = String.get_utf_8_uchar original_s si in
      let next_text = si + Uchar.utf_decode_length text_char in
      if Uchar.utf_decode_uchar query_char = Uchar.utf_decode_uchar text_char then
        loop (qi + Uchar.utf_decode_length query_char) next_text
          (mult +. 1.) (score' +. mult)
      else loop qi next_text 1. (score' -. 0.1)
  in
  loop 0 0 1. 0.

let score oquery ostr = score_prepared (prepare oquery) (prepare ostr)

(* cljs fuzzy-search-multi: max score over the extract fns, keep score>
   0, stable sort by score desc then first-field score desc, take
   `limit` *)
let fuzzy_search_multi ~extract_fns ~limit data query =
  let prepared_query = prepare query in
  data
  |> List.filter_map (fun item ->
         let field_scores =
           extract_fns
           |> List.map (fun f ->
                  match f item with
                  | "" -> None
                  | s -> Some (score_prepared prepared_query (prepare s)))
         in
         let best = List.filter_map Fun.id field_scores |> List.fold_left Float.max 0.0 in
         let first_score = match field_scores with Some s :: _ -> s | _ -> 0.0 in
         if best > 0.0 then Some (item, best, first_score) else None)
  |> List.stable_sort (fun (_, a, fa) (_, b, fb) ->
         match Float.compare b a with
         | 0 -> Float.compare fb fa
         | c -> c)
  |> (fun xs ->
       let rec take n = function
         | [] -> []
         | (it, _, _) :: tl when n > 0 -> it :: take (n - 1) tl
         | _ -> []
       in
       take limit xs)

let fuzzy_search ~extract ~limit data query =
  fuzzy_search_multi ~extract_fns:[ extract ] ~limit data query
