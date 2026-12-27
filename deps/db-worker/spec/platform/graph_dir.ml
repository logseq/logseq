(* logseq.common.graph-dir — encoded graph directory names. *)

let str_replace_all s old_s new_s =
  let n = String.length s and m = String.length old_s in
  if m = 0 then s
  else begin
    let b = Buffer.create n in
    let rec loop i =
      if i + m <= n && String.sub s i m = old_s then begin
        Buffer.add_string b new_s;
        loop (i + m)
      end else if i < n then begin
        Buffer.add_char b s.[i];
        loop (i + 1)
      end
    in
    loop 0;
    Buffer.contents b
  end

(* Graph directories use encodeURIComponent marks, literal spaces and
   ~XX escapes for UTF-8 bytes (including a literal tilde). *)
let add_escaped b code =
  if code < 128 then
    match Char.chr code with
    | ('A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '!'
      | '*' | '\'' | '(' | ')' | ' ') as c -> Buffer.add_char b c
    | _ -> Printf.bprintf b "~%02X" code
  else Printf.bprintf b "~%02X" code

let encode_graph_dir_name graph_name =
  let payload = Unicode.encode_utf8 (String.trim graph_name) in
  let b = Buffer.create (String.length payload) in
  String.iter (fun c -> add_escaped b (Char.code c)) payload;
  Buffer.contents b

let db_version_prefix = "logseq_db_"

(* repo->graph-dir-key — common-config/strip-leading-db-version-prefix
   trims before AND after the leading prefix strip; not-empty. *)
let repo_to_graph_dir_key (repo : string) : string option =
  let trimmed = String.trim repo in
  let key =
    String.trim
      (if
         String.length trimmed > String.length db_version_prefix
         && String.sub trimmed 0 (String.length db_version_prefix)
            = db_version_prefix
       then
         String.sub trimmed
           (String.length db_version_prefix)
           (String.length trimmed - String.length db_version_prefix)
       else trimmed)
  in
  if key = "" then None else Some key

(* repo->encoded-graph-dir-name = repo->graph-dir-key |>
   encode-graph-dir-name *)
let repo_to_encoded_graph_dir_name (repo : string) : string option =
  Option.map encode_graph_dir_name (repo_to_graph_dir_key repo)

(* repo-identity / same-repo? — canonical repo comparison used by the
   daemon's bound-repo check. *)
let repo_identity = repo_to_graph_dir_key

let same_repo (a : string) (b : string) : bool =
  match repo_identity a, repo_identity b with
  | Some a', Some b' -> a' = b'
  | _ -> false

(* worker-util/get-pool-name: "logseq-pool-" + graph with all
   db-version-prefix occurrences removed, "/" "\\" ":" -> "_" *)
let pool_name repo =
  let graph = String.trim (str_replace_all repo db_version_prefix "") in
  let graph =
    String.map (fun c -> match c with '/' | '\\' | ':' -> '_' | c -> c) graph
  in
  "logseq-pool-" ^ graph

(* ---------- decoding (list-graphs) ---------- *)

let contains_substring (s : string) (sub : string) : bool =
  let n = String.length s and m = String.length sub in
  let rec find i =
    i + m <= n && (String.sub s i m = sub || find (i + 1))
  in
  m = 0 || find 0

(* js/decodeURIComponent: %XX sequences are UTF-8 code units; malformed
   percent escapes or invalid UTF-8 raise a URIError, mapped to [None]. *)
let unescape_bytes s =
  let hex c =
    match c with
    | '0' .. '9' -> Some (Char.code c - Char.code '0')
    | 'a' .. 'f' -> Some (Char.code c - Char.code 'a' + 10)
    | 'A' .. 'F' -> Some (Char.code c - Char.code 'A' + 10)
    | _ -> None
  in
  let n = String.length s in
  let b = Buffer.create n in
  let rec loop i =
    if i >= n then Some ()
    else
      match s.[i] with
      | '%' ->
          if i + 2 < n then
            (match hex s.[i + 1], hex s.[i + 2] with
             | Some h1, Some h2 ->
                 Buffer.add_char b (Char.chr ((h1 * 16) + h2));
                 loop (i + 3)
             | _ -> None)
          else None
      | c ->
          Buffer.add_char b c;
          loop (i + 1)
  in
  match loop 0 with
  | None -> None
  | Some () ->
      Some (Buffer.contents b)

let uri_decode_opt text =
  try
    Unicode.encode_utf8 text |> unescape_bytes |> Option.map Unicode.decode_utf8_strict
  with Invalid_argument _ -> None

(* decode-graph-dir-name — cljs rejects names carrying the legacy
   encodings ("++" or "+3A+") outright, then requires the decoded name to
   be canonical: equal to its own trim and non-empty. *)
let decode_graph_dir_name (dir_name : string) : string option =
  if contains_substring dir_name "++" || contains_substring dir_name "+3A+" then
    None
  else
    match uri_decode_opt (str_replace_all dir_name "~" "%") with
    | None -> None
    | Some decoded ->
        let trimmed = String.trim decoded in
        if decoded = trimmed && trimmed <> "" then Some trimmed else None

(* legacy-dir-pattern — "++" | "+3A+" | "%" *)
let legacy_dir_pattern_re =
  Regexp.compile "(\\+\\+|\\+3A\\+|%)"

(* decode-legacy-graph-dir-name — only names carrying legacy encodings
   ("++", "+3A+" or URI escapes) decode; "+3A+" -> ":", "++" -> "/",
   then decodeURIComponent + trim. *)
let decode_legacy_graph_dir_name (dir_name : string) : string option =
  if Regexp.test legacy_dir_pattern_re dir_name then
    let compat_name =
      dir_name
      |> fun s -> str_replace_all s "+3A+" ":"
      |> fun s -> str_replace_all s "++" "/"
    in
    match uri_decode_opt compat_name with
    | Some decoded ->
        let trimmed = String.trim decoded in
        if trimmed = "" then None else Some trimmed
    | None -> None
  else None

(* decode-canonical-graph-dir-key — decoded name must not re-enter the
   db-version-prefix namespace. *)
let decode_canonical_graph_dir_key (encoded : string) : string option =
  match decode_graph_dir_name encoded with
  | Some decoded
    when encode_graph_dir_name decoded = encoded
         && not
           (String.length decoded >= String.length db_version_prefix
            && String.sub decoded 0 (String.length db_version_prefix)
               = db_version_prefix) ->
      Some decoded
  | _ -> None
