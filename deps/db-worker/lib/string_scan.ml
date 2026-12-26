(* Byte/character substring scans shared by text-heavy worker paths.  The
   comparison loop is top-level because a nested recursive closure closing
   over the candidate offset is allocated once per scanned position. *)

let rec match_bytes s offset pattern index pattern_len =
  index >= pattern_len
  || (s.[offset + index] = pattern.[index]
      && match_bytes s offset pattern (index + 1) pattern_len)

let match_at s offset pattern =
  let pattern_len = String.length pattern in
  offset >= 0
  && offset + pattern_len <= String.length s
  && match_bytes s offset pattern 0 pattern_len

let starts_with s prefix = match_at s 0 prefix

let ends_with s suffix =
  let offset = String.length s - String.length suffix in
  offset >= 0 && match_at s offset suffix

let use_naive_scan len pattern_len = pattern_len < 32 || len < 256

let rec scan_index_naive s pattern pattern_len len offset =
  if offset + pattern_len > len then -1
  else if match_bytes s offset pattern 0 pattern_len then offset
  else scan_index_naive s pattern pattern_len len (offset + 1)

let rec build_failure pattern failure index len =
  if index < Array.length failure then
    if pattern.[index] = pattern.[len] then begin
      failure.(index) <- len + 1;
      build_failure pattern failure (index + 1) (len + 1)
    end
    else if len = 0 then build_failure pattern failure (index + 1) 0
    else build_failure pattern failure index failure.(len - 1)

let rec scan_index_kmp s len pattern pattern_len failure index matched =
  if matched = pattern_len then index - matched
  else if index = len then -1
  else if s.[index] = pattern.[matched] then
    scan_index_kmp s len pattern pattern_len failure (index + 1) (matched + 1)
  else if matched = 0 then
    scan_index_kmp s len pattern pattern_len failure (index + 1) 0
  else scan_index_kmp s len pattern pattern_len failure index failure.(matched - 1)

let scan_index s pattern pattern_len len =
  if pattern_len > len then -1
  else if use_naive_scan len pattern_len then scan_index_naive s pattern pattern_len len 0
  else begin
    let failure = Array.make pattern_len 0 in
    build_failure pattern failure 1 0;
    scan_index_kmp s len pattern pattern_len failure 0 0
  end

let index_of s pattern =
  let pattern_len = String.length pattern in
  if pattern_len = 0 then Some 0
  else
    match scan_index s pattern pattern_len (String.length s) with
    | -1 -> None
    | index -> Some index

let contains s pattern =
  let pattern_len = String.length pattern in
  pattern_len = 0
  || scan_index s pattern pattern_len (String.length s) >= 0
