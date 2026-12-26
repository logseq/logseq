(* Port of src/main/frontend/common/search_fuzzy.cljs — the surface
   frontend.worker.search uses (clean-str, remove-accents,
   str-len-distance, search-normalize, score, fuzzy-search,
   fuzzy-search-multi). hanzi->initials and the zh-* helpers depend on
   the tiny-pinyin npm package and are intentionally not ported: the
   worker search path never calls them.
*)
(* transcribed verbatim from node_modules remove-accents@0.5.0 index.js characterMap *)
let accent_map = [
  ("À", "A");
  ("Á", "A");
  ("Â", "A");
  ("Ã", "A");
  ("Ä", "A");
  ("Å", "A");
  ("Ấ", "A");
  ("Ắ", "A");
  ("Ẳ", "A");
  ("Ẵ", "A");
  ("Ặ", "A");
  ("Æ", "AE");
  ("Ầ", "A");
  ("Ằ", "A");
  ("Ȃ", "A");
  ("Ả", "A");
  ("Ạ", "A");
  ("Ẩ", "A");
  ("Ẫ", "A");
  ("Ậ", "A");
  ("Ç", "C");
  ("Ḉ", "C");
  ("È", "E");
  ("É", "E");
  ("Ê", "E");
  ("Ë", "E");
  ("Ế", "E");
  ("Ḗ", "E");
  ("Ề", "E");
  ("Ḕ", "E");
  ("Ḝ", "E");
  ("Ȇ", "E");
  ("Ẻ", "E");
  ("Ẽ", "E");
  ("Ẹ", "E");
  ("Ể", "E");
  ("Ễ", "E");
  ("Ệ", "E");
  ("Ì", "I");
  ("Í", "I");
  ("Î", "I");
  ("Ï", "I");
  ("Ḯ", "I");
  ("Ȋ", "I");
  ("Ỉ", "I");
  ("Ị", "I");
  ("Ð", "D");
  ("Ñ", "N");
  ("Ò", "O");
  ("Ó", "O");
  ("Ô", "O");
  ("Õ", "O");
  ("Ö", "O");
  ("Ø", "O");
  ("Ố", "O");
  ("Ṍ", "O");
  ("Ṓ", "O");
  ("Ȏ", "O");
  ("Ỏ", "O");
  ("Ọ", "O");
  ("Ổ", "O");
  ("Ỗ", "O");
  ("Ộ", "O");
  ("Ờ", "O");
  ("Ở", "O");
  ("Ỡ", "O");
  ("Ớ", "O");
  ("Ợ", "O");
  ("Ù", "U");
  ("Ú", "U");
  ("Û", "U");
  ("Ü", "U");
  ("Ủ", "U");
  ("Ụ", "U");
  ("Ử", "U");
  ("Ữ", "U");
  ("Ự", "U");
  ("Ý", "Y");
  ("à", "a");
  ("á", "a");
  ("â", "a");
  ("ã", "a");
  ("ä", "a");
  ("å", "a");
  ("ấ", "a");
  ("ắ", "a");
  ("ẳ", "a");
  ("ẵ", "a");
  ("ặ", "a");
  ("æ", "ae");
  ("ầ", "a");
  ("ằ", "a");
  ("ȃ", "a");
  ("ả", "a");
  ("ạ", "a");
  ("ẩ", "a");
  ("ẫ", "a");
  ("ậ", "a");
  ("ç", "c");
  ("ḉ", "c");
  ("è", "e");
  ("é", "e");
  ("ê", "e");
  ("ë", "e");
  ("ế", "e");
  ("ḗ", "e");
  ("ề", "e");
  ("ḕ", "e");
  ("ḝ", "e");
  ("ȇ", "e");
  ("ẻ", "e");
  ("ẽ", "e");
  ("ẹ", "e");
  ("ể", "e");
  ("ễ", "e");
  ("ệ", "e");
  ("ì", "i");
  ("í", "i");
  ("î", "i");
  ("ï", "i");
  ("ḯ", "i");
  ("ȋ", "i");
  ("ỉ", "i");
  ("ị", "i");
  ("ð", "d");
  ("ñ", "n");
  ("ò", "o");
  ("ó", "o");
  ("ô", "o");
  ("õ", "o");
  ("ö", "o");
  ("ø", "o");
  ("ố", "o");
  ("ṍ", "o");
  ("ṓ", "o");
  ("ȏ", "o");
  ("ỏ", "o");
  ("ọ", "o");
  ("ổ", "o");
  ("ỗ", "o");
  ("ộ", "o");
  ("ờ", "o");
  ("ở", "o");
  ("ỡ", "o");
  ("ớ", "o");
  ("ợ", "o");
  ("ù", "u");
  ("ú", "u");
  ("û", "u");
  ("ü", "u");
  ("ủ", "u");
  ("ụ", "u");
  ("ử", "u");
  ("ữ", "u");
  ("ự", "u");
  ("ý", "y");
  ("ÿ", "y");
  ("Ā", "A");
  ("ā", "a");
  ("Ă", "A");
  ("ă", "a");
  ("Ą", "A");
  ("ą", "a");
  ("Ć", "C");
  ("ć", "c");
  ("Ĉ", "C");
  ("ĉ", "c");
  ("Ċ", "C");
  ("ċ", "c");
  ("Č", "C");
  ("č", "c");
  ("C̆", "C");
  ("c̆", "c");
  ("Ď", "D");
  ("ď", "d");
  ("Đ", "D");
  ("đ", "d");
  ("Ē", "E");
  ("ē", "e");
  ("Ĕ", "E");
  ("ĕ", "e");
  ("Ė", "E");
  ("ė", "e");
  ("Ę", "E");
  ("ę", "e");
  ("Ě", "E");
  ("ě", "e");
  ("Ĝ", "G");
  ("Ǵ", "G");
  ("ĝ", "g");
  ("ǵ", "g");
  ("Ğ", "G");
  ("ğ", "g");
  ("Ġ", "G");
  ("ġ", "g");
  ("Ģ", "G");
  ("ģ", "g");
  ("Ĥ", "H");
  ("ĥ", "h");
  ("Ħ", "H");
  ("ħ", "h");
  ("Ḫ", "H");
  ("ḫ", "h");
  ("Ĩ", "I");
  ("ĩ", "i");
  ("Ī", "I");
  ("ī", "i");
  ("Ĭ", "I");
  ("ĭ", "i");
  ("Į", "I");
  ("į", "i");
  ("İ", "I");
  ("ı", "i");
  ("Ĳ", "IJ");
  ("ĳ", "ij");
  ("Ĵ", "J");
  ("ĵ", "j");
  ("Ķ", "K");
  ("ķ", "k");
  ("Ḱ", "K");
  ("ḱ", "k");
  ("K̆", "K");
  ("k̆", "k");
  ("Ĺ", "L");
  ("ĺ", "l");
  ("Ļ", "L");
  ("ļ", "l");
  ("Ľ", "L");
  ("ľ", "l");
  ("Ŀ", "L");
  ("ŀ", "l");
  ("Ł", "l");
  ("ł", "l");
  ("Ḿ", "M");
  ("ḿ", "m");
  ("M̆", "M");
  ("m̆", "m");
  ("Ń", "N");
  ("ń", "n");
  ("Ņ", "N");
  ("ņ", "n");
  ("Ň", "N");
  ("ň", "n");
  ("ŉ", "n");
  ("N̆", "N");
  ("n̆", "n");
  ("Ō", "O");
  ("ō", "o");
  ("Ŏ", "O");
  ("ŏ", "o");
  ("Ő", "O");
  ("ő", "o");
  ("Œ", "OE");
  ("œ", "oe");
  ("P̆", "P");
  ("p̆", "p");
  ("Ŕ", "R");
  ("ŕ", "r");
  ("Ŗ", "R");
  ("ŗ", "r");
  ("Ř", "R");
  ("ř", "r");
  ("R̆", "R");
  ("r̆", "r");
  ("Ȓ", "R");
  ("ȓ", "r");
  ("Ś", "S");
  ("ś", "s");
  ("Ŝ", "S");
  ("ŝ", "s");
  ("Ş", "S");
  ("Ș", "S");
  ("ș", "s");
  ("ş", "s");
  ("Š", "S");
  ("š", "s");
  ("Ţ", "T");
  ("ţ", "t");
  ("ț", "t");
  ("Ț", "T");
  ("Ť", "T");
  ("ť", "t");
  ("Ŧ", "T");
  ("ŧ", "t");
  ("T̆", "T");
  ("t̆", "t");
  ("Ũ", "U");
  ("ũ", "u");
  ("Ū", "U");
  ("ū", "u");
  ("Ŭ", "U");
  ("ŭ", "u");
  ("Ů", "U");
  ("ů", "u");
  ("Ű", "U");
  ("ű", "u");
  ("Ų", "U");
  ("ų", "u");
  ("Ȗ", "U");
  ("ȗ", "u");
  ("V̆", "V");
  ("v̆", "v");
  ("Ŵ", "W");
  ("ŵ", "w");
  ("Ẃ", "W");
  ("ẃ", "w");
  ("X̆", "X");
  ("x̆", "x");
  ("Ŷ", "Y");
  ("ŷ", "y");
  ("Ÿ", "Y");
  ("Y̆", "Y");
  ("y̆", "y");
  ("Ź", "Z");
  ("ź", "z");
  ("Ż", "Z");
  ("ż", "z");
  ("Ž", "Z");
  ("ž", "z");
  ("ſ", "s");
  ("ƒ", "f");
  ("Ơ", "O");
  ("ơ", "o");
  ("Ư", "U");
  ("ư", "u");
  ("Ǎ", "A");
  ("ǎ", "a");
  ("Ǐ", "I");
  ("ǐ", "i");
  ("Ǒ", "O");
  ("ǒ", "o");
  ("Ǔ", "U");
  ("ǔ", "u");
  ("Ǖ", "U");
  ("ǖ", "u");
  ("Ǘ", "U");
  ("ǘ", "u");
  ("Ǚ", "U");
  ("ǚ", "u");
  ("Ǜ", "U");
  ("ǜ", "u");
  ("Ứ", "U");
  ("ứ", "u");
  ("Ṹ", "U");
  ("ṹ", "u");
  ("Ǻ", "A");
  ("ǻ", "a");
  ("Ǽ", "AE");
  ("ǽ", "ae");
  ("Ǿ", "O");
  ("ǿ", "o");
  ("Þ", "TH");
  ("þ", "th");
  ("Ṕ", "P");
  ("ṕ", "p");
  ("Ṥ", "S");
  ("ṥ", "s");
  ("X́", "X");
  ("x́", "x");
  ("Ѓ", "Г");
  ("ѓ", "г");
  ("Ќ", "К");
  ("ќ", "к");
  ("A̋", "A");
  ("a̋", "a");
  ("E̋", "E");
  ("e̋", "e");
  ("I̋", "I");
  ("i̋", "i");
  ("Ǹ", "N");
  ("ǹ", "n");
  ("Ồ", "O");
  ("ồ", "o");
  ("Ṑ", "O");
  ("ṑ", "o");
  ("Ừ", "U");
  ("ừ", "u");
  ("Ẁ", "W");
  ("ẁ", "w");
  ("Ỳ", "Y");
  ("ỳ", "y");
  ("Ȁ", "A");
  ("ȁ", "a");
  ("Ȅ", "E");
  ("ȅ", "e");
  ("Ȉ", "I");
  ("ȉ", "i");
  ("Ȍ", "O");
  ("ȍ", "o");
  ("Ȑ", "R");
  ("ȑ", "r");
  ("Ȕ", "U");
  ("ȕ", "u");
  ("B̌", "B");
  ("b̌", "b");
  ("Č̣", "C");
  ("č̣", "c");
  ("Ê̌", "E");
  ("ê̌", "e");
  ("F̌", "F");
  ("f̌", "f");
  ("Ǧ", "G");
  ("ǧ", "g");
  ("Ȟ", "H");
  ("ȟ", "h");
  ("J̌", "J");
  ("ǰ", "j");
  ("Ǩ", "K");
  ("ǩ", "k");
  ("M̌", "M");
  ("m̌", "m");
  ("P̌", "P");
  ("p̌", "p");
  ("Q̌", "Q");
  ("q̌", "q");
  ("Ř̩", "R");
  ("ř̩", "r");
  ("Ṧ", "S");
  ("ṧ", "s");
  ("V̌", "V");
  ("v̌", "v");
  ("W̌", "W");
  ("w̌", "w");
  ("X̌", "X");
  ("x̌", "x");
  ("Y̌", "Y");
  ("y̌", "y");
  ("A̧", "A");
  ("a̧", "a");
  ("B̧", "B");
  ("b̧", "b");
  ("Ḑ", "D");
  ("ḑ", "d");
  ("Ȩ", "E");
  ("ȩ", "e");
  ("Ɛ̧", "E");
  ("ɛ̧", "e");
  ("Ḩ", "H");
  ("ḩ", "h");
  ("I̧", "I");
  ("i̧", "i");
  ("Ɨ̧", "I");
  ("ɨ̧", "i");
  ("M̧", "M");
  ("m̧", "m");
  ("O̧", "O");
  ("o̧", "o");
  ("Q̧", "Q");
  ("q̧", "q");
  ("U̧", "U");
  ("u̧", "u");
  ("X̧", "X");
  ("x̧", "x");
  ("Z̧", "Z");
  ("z̧", "z");
  ("й", "и");
  ("Й", "И");
  ("ё", "е");
  ("Ё", "Е");
]

(* Preserve the map's leftmost-first replacement order within each
   first-character bucket, including keys made of multiple codepoints. *)
let accent_candidates =
  let buckets = Hashtbl.create 32 in
  List.iter
    (fun (key, replacement) ->
       let first = key.[0] in
       let candidates = Option.value (Hashtbl.find_opt buckets first) ~default:[] in
       Hashtbl.replace buckets first ((key, replacement) :: candidates))
    (List.rev accent_map);
  buckets

let rec accent_key_matches s offset key j =
  j = String.length key
  || (s.[offset + j] = key.[j] && accent_key_matches s offset key (j + 1))

let rec accent_at s offset = function
  | [] -> None
  | (key, replacement) :: rest ->
      let length = String.length key in
      if offset + length <= String.length s && accent_key_matches s offset key 0 then
        Some (length, replacement)
      else accent_at s offset rest

let remove_accents (s : string) : string =
  let len = String.length s in
  let candidates_at i =
    try Hashtbl.find accent_candidates s.[i] with Not_found -> []
  in
  let rec scan_output buf i =
    if i < len then begin
      match accent_at s i (candidates_at i) with
      | Some (klen, rep) ->
          Buffer.add_string buf rep;
          scan_output buf (i + klen)
      | None ->
          Buffer.add_char buf s.[i];
          scan_output buf (i + 1)
    end
  in
  let rec scan_input i =
    if i >= len then s
    else
      match accent_at s i (candidates_at i) with
      | Some (klen, rep) ->
          let buf = Buffer.create len in
          Buffer.add_substring buf s 0 i;
          Buffer.add_string buf rep;
          scan_output buf (i + klen);
          Buffer.contents buf
      | None -> scan_input (i + 1)
  in
  scan_input 0

(* UTF-16 code units — cljs iterates strings by JS UTF-16 units
   ((seq s), .-length, .indexOf), so score/length math must count
   units, not codepoints or bytes. *)

let max_string_length = 1000.0

let utf16_units = Unicode.utf16_units
let utf16_length = Unicode.js_length

(* cljs search-fuzzy/clean-str: lower-case, strip [ \ / _ ] ( ) chars,
   lower-case again. *)
let clean_str (s : string) : string =
  let is_clean c =
    match c with
    | '[' | ' ' | '/' | '_' | ']' | '(' | ')' -> false
    | _ -> true
  in
  let lowered = Unicode.lowercase s in
  let buf = Buffer.create (String.length lowered) in
  String.iter (fun c -> if is_clean c then Buffer.add_char buf c) lowered;
  Unicode.lowercase (Buffer.contents buf)

(* cljs search-fuzzy/str-len-distance *)
let str_len_distance s1 s2 =
  let c1 = utf16_length s1 and c2 = utf16_length s2 in
  let maxed = max c1 c2 and mined = min c1 c2 in
  if maxed = 0 then 1.0
  else 1.0 -. (Float.of_int (maxed - mined) /. Float.of_int maxed)

let lowercase_ascii_preserving (s : string) =
  let len = String.length s in
  let rec needs_case i =
    if i = len then false
    else
      let c = Char.code s.[i] in
      (c >= Char.code 'A' && c <= Char.code 'Z') || needs_case (i + 1)
  in
  if needs_case 0 then String.lowercase_ascii s else s

(* Normalization is pure and search repeatedly revisits the same page/block
   spellings while a user types. Bound each flag-specific cache by the bytes
   it pins rather than by title length: hostile long titles are exactly the
   inputs whose repeated normalization is expensive. *)
type search_normalize_cache =
  { table : (string, string) Hashtbl.t
  ; mutable bytes : int
  }

let search_normalize_cache_budget = 4 * 1024 * 1024
let search_normalize_entry_overhead = 64
let new_search_normalize_cache () = { table = Hashtbl.create 256; bytes = 0 }
let cache_lower_remove = new_search_normalize_cache ()
let cache_lower_keep = new_search_normalize_cache ()
let cache_case_remove = new_search_normalize_cache ()
let cache_case_keep = new_search_normalize_cache ()
let cache_normalize_score = new_search_normalize_cache ()
let search_normalize_cache_mu = Mutex.create ()

let search_normalize_cache lower_case remove_accents_flag =
  match lower_case, remove_accents_flag with
  | true, true -> cache_lower_remove
  | true, false -> cache_lower_keep
  | false, true -> cache_case_remove
  | false, false -> cache_case_keep

let search_normalize_entry_bytes input normalized =
  String.length input + search_normalize_entry_overhead
  + if input == normalized then 0 else String.length normalized

let compute_search_normalize ~lower_case remove_accents_flag (s : string) =
  let len = String.length s in
  let rec ascii_only i = i = len || (Char.code s.[i] < 0x80 && ascii_only (i + 1)) in
  if ascii_only 0 then
    (* ASCII has no NFKC compatibility decomposition and no accents to
       strip. Most search candidates take this path, so avoid decoding and
       rebuilding them through the full Unicode normalizer. *)
    if lower_case then lowercase_ascii_preserving s else s
  else
    let s' = if lower_case then Unicode.lowercase s else s in
    let normalized = Unicode.nfkc s' in
    if remove_accents_flag then remove_accents normalized else normalized

(* cljs search-fuzzy/search-normalize *)
let search_normalize ?(lower_case = true) remove_accents_flag (s : string) : string =
  let cache = search_normalize_cache lower_case remove_accents_flag in
  match
    Mutex.protect search_normalize_cache_mu (fun () -> Hashtbl.find_opt cache.table s)
  with
  | Some normalized -> normalized
  | None ->
      let normalized = compute_search_normalize ~lower_case remove_accents_flag s in
      let entry_bytes = search_normalize_entry_bytes s normalized in
      if entry_bytes <= search_normalize_cache_budget then
        Mutex.protect search_normalize_cache_mu (fun () ->
            if cache.bytes + entry_bytes > search_normalize_cache_budget then begin
              Hashtbl.clear cache.table;
              cache.bytes <- 0
            end;
            Hashtbl.replace cache.table s normalized;
            cache.bytes <- cache.bytes + entry_bytes);
      normalized

(* Cache the composition as well as the inner normalization. Otherwise even
   a cache hit still lowercases and copies the whole candidate in clean_str
   before lookup, which dominates repeated searches over long titles. *)
let normalize_for_score s =
  match
    Mutex.protect search_normalize_cache_mu (fun () -> Hashtbl.find_opt cache_normalize_score.table s)
  with
  | Some normalized -> normalized
  | None ->
      let normalized = search_normalize true (clean_str s) in
      let entry_bytes = search_normalize_entry_bytes s normalized in
      if entry_bytes <= search_normalize_cache_budget then
        Mutex.protect search_normalize_cache_mu (fun () ->
            if cache_normalize_score.bytes + entry_bytes > search_normalize_cache_budget then begin
              Hashtbl.clear cache_normalize_score.table;
              cache_normalize_score.bytes <- 0
            end;
            Hashtbl.replace cache_normalize_score.table s normalized;
            cache_normalize_score.bytes <- cache_normalize_score.bytes + entry_bytes);
      normalized

type unit_cursor = {
  text : string;
  units : int array option;
  mutable pos : int;
  mutable pending_low : int;
  mutable units_read : int;
}

let native_utf8_strings = Sys.backend_type <> Other "Melange"

let make_unit_cursor text =
  {
    text;
    units = (if native_utf8_strings then None else Some (utf16_units text));
    pos = 0;
    pending_low = -1;
    units_read = 0;
  }

(* Return -1 at end. UTF-16 units are non-negative, so the sentinel avoids
   one option allocation per scanned character. *)
let next_unit cursor =
  match cursor.units with
  | Some units ->
      if cursor.pos >= Array.length units then -1
      else begin
        let unit = units.(cursor.pos) in
        cursor.pos <- cursor.pos + 1;
        cursor.units_read <- cursor.units_read + 1;
        unit
      end
  | None ->
      if cursor.pending_low >= 0 then begin
        let unit = cursor.pending_low in
        cursor.pending_low <- -1;
        cursor.units_read <- cursor.units_read + 1;
        unit
      end
      else if cursor.pos >= String.length cursor.text then -1
      else begin
        let decoded = String.get_utf_8_uchar cursor.text cursor.pos in
        let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
        cursor.pos <- cursor.pos + Uchar.utf_decode_length decoded;
        cursor.units_read <- cursor.units_read + 1;
        if cp <= 0xFFFF then cp
        else begin
          let cp' = cp - 0x10000 in
          cursor.pending_low <- 0xDC00 lor (cp' land 0x3FF);
          0xD800 lor (cp' lsr 10)
        end
      end

let str_len_distance_units len1 len2 =
  let maxed = max len1 len2 and mined = min len1 len2 in
  if maxed = 0 then 1.0
  else 1.0 -. (Float.of_int (maxed - mined) /. Float.of_int maxed)

(* cljs search-fuzzy/score — loops over UTF-16 units like cljs seq. Native
   decodes those units on demand so a long candidate does not allocate a
   second array as large as its title. Melange keeps its array-backed text
   representation behind the same cursor contract. *)
let score_normalized_units (qu : int array) (original_s : string) : float =
  let qlen = Array.length qu and slen = utf16_length original_s in
  (* .indexOf original_s query at unit level. KMP preserves the first-match
     result while streaming the target units instead of copying them. *)
  let index_of () =
    if qlen = 0 then 0
    else if qlen > slen then -1
    else
      let prefix = Array.make qlen 0 in
      let rec build matched i =
        if i < qlen then begin
          if qu.(i) = qu.(matched) then begin
            prefix.(i) <- matched + 1;
            build (matched + 1) (i + 1)
          end
          else if matched > 0 then build prefix.(matched - 1) i
          else begin
            prefix.(i) <- 0;
            build 0 (i + 1)
          end
        end
      in
      build 0 1;
      let cursor = make_unit_cursor original_s in
      let qi = ref 0 and pos = ref 0 and result = ref (-1) in
      let exhausted = ref false in
      while !result < 0 && not !exhausted do
        let unit = next_unit cursor in
        if unit < 0 then exhausted := true
        else begin
          while !qi > 0 && unit <> qu.(!qi) do
            qi := prefix.(!qi - 1)
          done;
          if unit = qu.(!qi) then
            if !qi + 1 = qlen then result := !pos - !qi
            else incr qi;
          incr pos
        end
      done;
      !result
  in
  let starts_with () =
    if qlen > slen then false
    else begin
      let cursor = make_unit_cursor original_s in
      let qi = ref 0 and matches = ref true and exhausted = ref false in
      while !matches && not !exhausted && !qi < qlen do
        let unit = next_unit cursor in
        if unit < 0 then exhausted := true
        else if unit <> qu.(!qi) then matches := false
        else incr qi
      done;
      !matches && not !exhausted
    end
  in
  let cursor = make_unit_cursor original_s in
  (* Keep the mutable multiplier/score in a flat float array.  Storing them in
     refs or passing them through the recursive loop boxes a fresh float for
     every scanned UTF-16 unit, which dominates allocation on long titles. *)
  let state = Array.make 2 0.0 in
  state.(0) <- 1.0;
  let qi = ref 0 and exhausted = ref false in
  while not !exhausted && !qi < qlen do
    let unit = next_unit cursor in
    if unit < 0 then exhausted := true
    else if qu.(!qi) = unit then begin
      state.(1) <- state.(0) +. state.(1);
      incr qi;
      state.(0) <- state.(0) +. 1.0
    end
    else begin
      state.(0) <- 1.0;
      state.(1) <- state.(1) -. 0.1
    end
  done;
  if !exhausted then 0.0
  else begin
    let result = state.(1) +. str_len_distance_units qlen slen in
    let result =
      result
      +. (if starts_with () then max_string_length +. 10.0
          else if index_of () >= 0 then max_string_length
          else 0.0)
    in
    result +. (if cursor.units_read >= slen then 1.0 else 0.0)
  end

let score_normalized (query : string) (original_s : string) : float =
  score_normalized_units (utf16_units query) original_s

let score (oquery : string) (ostr : string) : float =
  score_normalized (normalize_for_score oquery) (normalize_for_score ostr)

(* cljs search-fuzzy/fuzzy-search *)
let fuzzy_search ?(limit = 20) ?(extract_fn = fun x -> x) data query =
  data
  |> List.filter_map (fun item ->
         let s = extract_fn item in
         let sc = score query s in
         if sc > 0.0 then Some (item, sc) else None)
  |> List.sort (fun (_, a) (_, b) -> compare b a)
  |> (fun xs ->
       let rec take n = function
         | [] -> []
         | _ when n <= 0 -> []
         | (x, _) :: rest -> x :: take (n - 1) rest
       in
       take limit xs)

(* cljs search-fuzzy/fuzzy-search-multi — best score across extract fns *)
let fuzzy_search_multi ?(limit = 20) ~extract_fns data query =
  data
  |> List.filter_map (fun item ->
         let field_scores =
           extract_fns
           |> List.map (fun f ->
                  match f item with
                  | Some s when String.length (Unicode.trim s) > 0 -> Some (score query s)
                  | _ -> None)
         in
         let best = List.fold_left (fun acc sc -> Float.max acc sc) 0.0
             (List.filter_map Fun.id field_scores) in
         let first_score = match field_scores with Some sc :: _ -> sc | _ -> 0.0 in
         if best > 0.0 then Some (item, best, first_score) else None)
  |> List.stable_sort (fun (_, a, fa) (_, b, fb) ->
         match Float.compare b a with
         | 0 -> Float.compare fb fa
         | c -> c)
  |> (fun xs ->
       let rec take n = function
         | [] -> []
         | _ when n <= 0 -> []
         | (x, _, _) :: rest -> x :: take (n - 1) rest
       in
       take limit xs)
