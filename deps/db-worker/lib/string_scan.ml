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

let rec scan_index s pattern pattern_len len offset =
  if offset + pattern_len > len then None
  else if match_bytes s offset pattern 0 pattern_len then Some offset
  else scan_index s pattern pattern_len len (offset + 1)

let index_of s pattern =
  let pattern_len = String.length pattern in
  if pattern_len = 0 then Some 0
  else scan_index s pattern pattern_len (String.length s) 0

let rec scan_contains s pattern pattern_len len offset =
  if offset + pattern_len > len then false
  else
    match_bytes s offset pattern 0 pattern_len
    || scan_contains s pattern pattern_len len (offset + 1)

let contains s pattern =
  let pattern_len = String.length pattern in
  pattern_len = 0
  || scan_contains s pattern pattern_len (String.length s) 0
