(* Port of src/main/frontend/common/search_fuzzy.cljs (score +
   fuzzy-search) so [[ ]] and # popups rank like cljs. Accent handling:
   NFD + strip combining marks approximates the remove-accents lib for
   Latin input; CJK is unaffected. Normalize host text to UTF-8 at the
   scoring boundary, then compare complete Unicode characters.

   Portability: String.prototype.normalize('NFKC') and
   String.prototype.toLowerCase() are implemented over the generated
   Unicode_data per-codepoint tables so the module compiles in byte,
   native, and Melange modes. Sequence-level NFKC details (canonical
   ordering of combining marks, composition) are outside the search
   use-case: precomposed Latin input decomposes identically. *)

(* Native text is UTF-8; Melange text contains UTF-16 code units. The
   normalization tables below contain UTF-8 bytes on every backend. *)
let utf8_bytes text =
  match Sys.backend_type with
  | Native | Bytecode -> text
  | Other "Melange" ->
      if not (String.exists (fun c -> Char.code c >= 0x80) text) then text
      else
        let buffer = Buffer.create (String.length text) in
        let index = ref 0 in
        while !index < String.length text do
          let first = Char.code text.[!index] in
          incr index;
          let codepoint =
            if first >= 0xD800 && first <= 0xDBFF
               && !index < String.length text then
              let second = Char.code text.[!index] in
              if second >= 0xDC00 && second <= 0xDFFF then begin
                incr index;
                0x10000 + ((first - 0xD800) lsl 10) + second - 0xDC00
              end else first
            else first in
          Buffer.add_utf_8_uchar buffer (Uchar.of_int codepoint)
        done;
        Buffer.contents buffer
  | Other backend -> invalid_arg ("Fuzzy: unsupported text backend " ^ backend)

let hanzi_initials text =
  let bytes = utf8_bytes text in
  let result = Buffer.create (String.length text) in
  let offset = ref 0 and source_offset = ref 0 and word_start = ref true in
  while !offset < String.length bytes do
    let decoded = String.get_utf_8_uchar bytes !offset in
    let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
    let width = Uchar.utf_decode_length decoded in
    let source_width = match Sys.backend_type with
      | Other "Melange" -> if cp > 0xffff then 2 else 1
      | _ -> width in
    if (cp >= 0x3400 && cp <= 0x4dbf) || (cp >= 0x4e00 && cp <= 0x9fff) then begin
      let initial = Pinyin_data.initials.[cp - 0x3400] in
      if initial = '.' then Buffer.add_substring result text !source_offset source_width
      else Buffer.add_char result initial;
      word_start := true
    end else if cp = 0x20 then word_start := true
    else if (cp >= 0x41 && cp <= 0x5a) || (cp >= 0x61 && cp <= 0x7a)
         || (cp >= 0x30 && cp <= 0x39) then begin
      if !word_start then Buffer.add_char result (Char.lowercase_ascii (Char.chr cp));
      word_start := false
    end;
    offset := !offset + width;
    source_offset := !source_offset + source_width
  done;
  Buffer.contents result

(* Internal normalization helpers consume UTF-8 bytes. Public scoring
   and search functions accept host text and return original items. *)

(* binary search in a sorted (codepoint, replacement) table *)
let rec lookup_scan table cp lo hi =
  if lo > hi then None
  else begin
    let mid = (lo + hi) / 2 in
    let k, v = table.(mid) in
    if k = cp then Some v
    else if k < cp then lookup_scan table cp (mid + 1) hi
    else lookup_scan table cp lo (mid - 1)
  end

let lookup table cp = lookup_scan table cp 0 (Array.length table - 1)

let map_codepoints table s =
  let n = String.length s in
  let rec needs_mapping i =
    if i >= n then false
    else begin
      let decoded = String.get_utf_8_uchar s i in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      let w = Uchar.utf_decode_length decoded in
      match lookup table cp with
      | Some _ -> true
      | None -> needs_mapping (i + w)
    end
  in
  if not (needs_mapping 0) then s
  else begin
    let b = Buffer.create n in
    let i = ref 0 in
    while !i < n do
      let decoded = String.get_utf_8_uchar s !i in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      let w = Uchar.utf_decode_length decoded in
      (match lookup table cp with
       | Some rep -> Buffer.add_string b rep
       | None -> Buffer.add_substring b s !i w);
      i := !i + w
    done;
    Buffer.contents b
  end

(* String.prototype.normalize('NFKC'), per codepoint *)
let nfkd s = map_codepoints Unicode_data.nfkd s

(* String.prototype.toLowerCase(): per codepoint, plus the
   string-final sigma fix (U+03C3 -> U+03C2). *)
let lowercase s =
  let r = map_codepoints Unicode_data.lower s in
  let n = String.length r in
  if n >= 2 && Char.code r.[n - 2] = 0xCF && Char.code r.[n - 1] = 0x83 then begin
    let b = Bytes.of_string r in
    Bytes.set b (n - 1) '\x82';
    Bytes.unsafe_to_string b
  end else r

(* ---- original implementation (unchanged semantics) ---- *)

let strip_combining s =
  let n = String.length s in
  let rec has_combining i =
    if i >= n then false
    else if Char.code s.[i] = 0xCC && i + 1 < n then begin
      let c2 = Char.code s.[i + 1] in
      if c2 >= 0x80 && c2 <= 0xBF then true
      else has_combining (i + 1)
    end
    else has_combining (i + 1)
  in
  if not (has_combining 0) then s
  else begin
    let b = Buffer.create n in
    let i = ref 0 in
    while !i < n do
      let c = Char.code s.[!i] in
      if c = 0xCC && !i + 1 < n then
        (* U+0300–U+036F encode as 0xCC 0x80–0xBF *)
        let c2 = Char.code s.[!i + 1] in
        if c2 >= 0x80 && c2 <= 0xBF then i := !i + 2
        else begin
          Buffer.add_char b s.[!i];
          incr i
        end
      else begin
        Buffer.add_char b s.[!i];
        incr i
      end
    done;
    Buffer.contents b
  end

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
  let rec loop i =
    if i = n then true
    else if String.get s i <> String.get prefix i then false
    else loop (i + 1)
  in
  String.length s >= n && loop 0

let index_of s sub =
  let n = String.length s and m = String.length sub in
  let rec matches i j =
    if j = m then true
    else if String.get s (i + j) <> String.get sub j then false
    else matches i (j + 1)
  in
  let rec scan i =
    if i + m > n then None
    else if matches i 0 then Some i
    else scan (i + 1)
  in
  if m = 0 then Some 0 else scan 0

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
