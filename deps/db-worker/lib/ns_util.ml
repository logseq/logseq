(* logseq.common.util.namespace — namespace page helpers. *)

let parent_char = "/"
let namespace_char = "/"

let str_starts_with (s : string) (prefix : string) : bool =
  String_scan.starts_with s prefix

let str_contains (s : string) (sub : string) : bool =
  String_scan.contains s sub

let rec first_index_char_from (s : string) (c : char) (len : int) (i : int) : int =
  if i >= len then -1 else if s.[i] = c then i else first_index_char_from s c len (i + 1)

let first_index_char (s : string) (c : char) : int =
  first_index_char_from s c (String.length s) 0

let rec last_index_char_from (s : string) (c : char) (i : int) : int =
  if i < 0 then -1 else if s.[i] = c then i else last_index_char_from s c (i - 1)

let last_index_char (s : string) (c : char) : int =
  last_index_char_from s c (String.length s - 1)

let rec byte_eq_at (s : string) (sub : string) i n j =
  j >= n || (s.[i + j] = sub.[j] && byte_eq_at s sub i n (j + 1))

let rec contains_bytes_within (s : string) (sub : string) len n i =
  if i + n > len then false
  else if byte_eq_at s sub i n 0 then true
  else contains_bytes_within s sub len n (i + 1)

let prefix_equals_slice (s : string) (len : int) (prefix : string) : bool =
  len = String.length prefix && byte_eq_at s prefix 0 len 0

let contains_within (s : string) (sub : string) (len : int) : bool =
  let n = String.length sub in
  n = 0 || contains_bytes_within s sub len n 0

(* `new URL(s)` parseability — approximates the WHATWG basic URL parser:
   leading/trailing C0-control-or-space are trimmed and tab/LF/CR removed
   before parsing; then a `scheme:` prefix is required; special schemes
   need a valid host; non-special `//` authorities follow opaque-host
   rules; anything else parses. *)
type url_parse = { scheme : string; rest : string }

let special_schemes = [ "http"; "https"; "ws"; "wss"; "ftp" ]

let is_scheme_start c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')

let is_scheme_char c =
  is_scheme_start c || (c >= '0' && c <= '9') || c = '+' || c = '-' || c = '.'

let is_forbidden_host_char c =
  Char.code c <= 0x20
  ||
  match c with
  | '#' | '<' | '>' | '?' | '\\' | '^' | '|' -> true
  | _ -> false

let all_digits s = String.for_all (fun c -> c >= '0' && c <= '9') s

let is_hex c =
  (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

let valid_ipv4 (s : string) : bool =
  let valid_part part =
    let n = String.length part in
    n >= 1 && n <= 3
    && all_digits part
    && (n = 1 || part.[0] <> '0')
    && int_of_string part <= 255
  in
  match String.split_on_char '.' s with
  | [ a; b; c; d ] -> List.for_all valid_part [ a; b; c; d ]
  | _ -> false

let valid_hextet (s : string) : bool =
  let n = String.length s in
  n >= 1 && n <= 4 && String.for_all is_hex s

let valid_ipv6_side ?(allow_ipv4 = true) (side : string) : int option =
  if side = "" then Some 0
  else
    let rec loop parts acc =
      match parts with
      | [] -> Some acc
      | [ last ] ->
          if allow_ipv4 && valid_ipv4 last then Some (acc + 2)
          else if valid_hextet last then Some (acc + 1)
          else None
      | part :: rest ->
          if valid_hextet part then loop rest (acc + 1) else None
    in
    loop (String.split_on_char ':' side) 0

let index_of_sub_opt (s : string) (sub : string) : int option =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then None
    else if String.sub s i m = sub then Some i
    else go (i + 1)
  in
  go 0

let count_compression_markers (s : string) : int =
  let n = String.length s in
  let rec go i acc =
    if i + 1 >= n then acc
    else if s.[i] = ':' && s.[i + 1] = ':' then go (i + 2) (acc + 1)
    else go (i + 1) acc
  in
  go 0 0

(* RFC 3986 IPv6 literals as required by WHATWG URL: eight 16-bit
   hextets, one zero-compression marker, and an optional trailing IPv4
   address that counts as two hextets. Zone identifiers are invalid. *)
let valid_ipv6 (s : string) : bool =
  if s = "" || str_contains s "%" || str_contains s ":::" then false
  else
    let markers = count_compression_markers s in
    if markers > 1 then false
    else if markers = 1 then
      match index_of_sub_opt s "::" with
      | None -> false
      | Some i ->
          let left = String.sub s 0 i in
          let right =
            String.sub s (i + 2) (String.length s - i - 2)
          in
          (match valid_ipv6_side ~allow_ipv4:false left, valid_ipv6_side right with
           | Some left_count, Some right_count -> left_count + right_count < 8
           | _ -> false)
    else
      match valid_ipv6_side s with
      | Some count -> count = 8
      | None -> false

let valid_port (s : string) : bool =
  s = ""
  || all_digits s
     &&
     let rec loop i acc =
       if i = String.length s then true
       else
         let acc = (acc * 10) + (Char.code s.[i] - Char.code '0') in
         acc <= 65535 && loop (i + 1) acc
     in
     loop 0 0

(* every '%' must start a 2-hex percent-encoding (special-scheme hosts) *)
let valid_pct (s : string) : bool =
  let n = String.length s in
  let rec go i =
    if i >= n then true
    else if s.[i] = '%' then i + 2 < n && is_hex s.[i + 1] && is_hex s.[i + 2] && go (i + 3)
    else go (i + 1)
  in
  go 0

type authority_kind = Special_authority | File_authority | Opaque_authority

let digit_value c =
  if c >= '0' && c <= '9' then Some (Char.code c - Char.code '0')
  else if c >= 'a' && c <= 'f' then Some (Char.code c - Char.code 'a' + 10)
  else if c >= 'A' && c <= 'F' then Some (Char.code c - Char.code 'A' + 10)
  else None

(* WHATWG IPv4 numbers may be decimal, octal (`0` prefix), or hexadecimal
   (`0x` prefix). Keep values saturated just above the largest valid IPv4
   number so arbitrary-length inputs cannot overflow. *)
let parse_ipv4_number (part : string) : int64 option =
  let n = String.length part in
  if n = 0 then None
  else
    let radix, offset =
      if n >= 2 && part.[0] = '0' && (part.[1] = 'x' || part.[1] = 'X') then (16, 2)
      else if n >= 2 && part.[0] = '0' then (8, 1)
      else (10, 0)
    in
    if offset >= n then Some 0L
    else
      let rec loop i acc =
        if i = n then Some acc
        else
          match digit_value part.[i] with
          | Some digit when digit < radix ->
              let acc =
                if acc > 4294967296L then acc
                else
                  min 4294967297L
                    (Int64.add
                       (Int64.mul acc (Int64.of_int radix))
                       (Int64.of_int digit))
              in
              loop (i + 1) acc
          | _ -> None
      in
      loop offset 0L

let ipv4_numberish (part : string) : bool =
  let n = String.length part in
  (n > 0 && all_digits part)
  || (n >= 2 && part.[0] = '0' && (part.[1] = 'x' || part.[1] = 'X')
      && (n = 2 ||
          let rec hex_digits i = i = n || (is_hex part.[i] && hex_digits (i + 1)) in
          hex_digits 2))

(* A domain whose final label is numeric is parsed as IPv4 by `new URL`.
   Other domains are hostnames; this parser intentionally does not implement
   IDNA validation. *)
let valid_ipv4_host (host : string) : bool =
  let parts = String.split_on_char '.' host in
  let parts =
    match List.rev parts with
    | "" :: rest -> List.rev rest
    | _ -> parts
  in
  let ends_numeric =
    match List.rev parts with
    | last :: _ -> ipv4_numberish last
    | [] -> false
  in
  if not ends_numeric then true
  else
    let count = List.length parts in
    if count < 1 || count > 4 then false
    else
      let rec parse_all = function
        | [] -> Some []
        | part :: rest ->
            (match parse_ipv4_number part, parse_all rest with
             | Some number, Some numbers -> Some (number :: numbers)
             | _ -> None)
      in
      match parse_all parts with
      | None -> false
      | Some numbers ->
          let last = List.nth numbers (count - 1) in
          let rec power n acc =
            if n = 0 then acc else power (n - 1) (Int64.mul acc 256L)
          in
          let last_limit = power (5 - count) 1L in
          let rec leading_valid = function
            | [] -> true
            | [ _ ] -> true
            | number :: rest -> number <= 255L && leading_valid rest
          in
          leading_valid numbers && last < last_limit

let split_host_port (host_port : string) : (string * string option * bool) option =
  if str_starts_with host_port "[" then
    match String.index_opt host_port ']' with
    | None -> None
    | Some j ->
        let literal = String.sub host_port 1 (j - 1) in
        let after = String.sub host_port (j + 1) (String.length host_port - j - 1) in
        if not (valid_ipv6 literal) then None
        else if after = "" then Some (literal, None, true)
        else if str_starts_with after ":" then
          Some (literal, Some (String.sub after 1 (String.length after - 1)), true)
        else None
  else if str_contains host_port "[" || str_contains host_port "]" then None
  else
    let colon_positions =
      let rec loop i acc =
        if i = String.length host_port then List.rev acc
        else loop (i + 1) (if host_port.[i] = ':' then i :: acc else acc)
      in
      loop 0 []
    in
    match colon_positions with
    | [] -> Some (host_port, None, false)
    | [ colon ] ->
        Some
          (String.sub host_port 0 colon,
           Some (String.sub host_port (colon + 1) (String.length host_port - colon - 1)),
           false)
    | _ -> None

let is_forbidden_domain_char c =
  Char.code c = 0x7f || is_forbidden_host_char c
  ||
  match c with
  | '%' | '/' | ':' | '@' | '[' | ']' -> true
  | _ -> false

let percent_decode_host (host : string) : string option =
  if not (valid_pct host) then None
  else
    let n = String.length host in
    let buf = Buffer.create n in
    let hex_at i =
      match digit_value host.[i] with
      | Some digit when digit < 16 -> digit
      | _ -> 0
    in
    let rec loop i =
      if i >= n then Some (Buffer.contents buf)
      else if host.[i] = '%' then begin
        Buffer.add_char buf (Char.chr ((hex_at (i + 1) * 16) + hex_at (i + 2)));
        loop (i + 3)
      end else begin
        Buffer.add_char buf host.[i];
        loop (i + 1)
      end
    in
    loop 0

let continuation_byte (s : string) (i : int) : bool =
  i < String.length s && Char.code s.[i] >= 0x80 && Char.code s.[i] <= 0xbf

(* WHATWG host parsing UTF-8-decodes the percent-decoded domain without
   replacement. Reject overlong forms, surrogates, truncation, and malformed
   continuation bytes. *)
let valid_utf8 (s : string) : bool =
  let n = String.length s in
  let rec loop i =
    if i >= n then true
    else
      let c = Char.code s.[i] in
      if c <= 0x7f then loop (i + 1)
      else if c >= 0xc2 && c <= 0xdf then
        continuation_byte s (i + 1) && loop (i + 2)
      else if c = 0xe0 then
        i + 2 < n
        && Char.code s.[i + 1] >= 0xa0 && Char.code s.[i + 1] <= 0xbf
        && continuation_byte s (i + 2)
        && loop (i + 3)
      else if c >= 0xe1 && c <= 0xec then
        continuation_byte s (i + 1) && continuation_byte s (i + 2) && loop (i + 3)
      else if c = 0xed then
        i + 2 < n
        && Char.code s.[i + 1] >= 0x80 && Char.code s.[i + 1] <= 0x9f
        && continuation_byte s (i + 2)
        && loop (i + 3)
      else if c >= 0xee && c <= 0xef then
        continuation_byte s (i + 1) && continuation_byte s (i + 2) && loop (i + 3)
      else if c = 0xf0 then
        i + 3 < n
        && Char.code s.[i + 1] >= 0x90 && Char.code s.[i + 1] <= 0xbf
        && continuation_byte s (i + 2) && continuation_byte s (i + 3)
        && loop (i + 4)
      else if c >= 0xf1 && c <= 0xf3 then
        continuation_byte s (i + 1) && continuation_byte s (i + 2)
        && continuation_byte s (i + 3) && loop (i + 4)
      else if c = 0xf4 then
        i + 3 < n
        && Char.code s.[i + 1] >= 0x80 && Char.code s.[i + 1] <= 0x8f
        && continuation_byte s (i + 2) && continuation_byte s (i + 3)
        && loop (i + 4)
      else false
  in
  loop 0

(* Only percent-encoded bytes need UTF-8 validation. Raw input text is
   already Unicode; on Melange it is represented as UTF-16 code units rather
   than UTF-8 bytes. A multi-byte encoded codepoint is necessarily written as
   consecutive percent bytes, so each contiguous percent run can be validated
   independently. *)
let valid_encoded_utf8_sequences (host : string) : bool =
  let n = String.length host in
  let rec scan i =
    if i >= n then true
    else if host.[i] <> '%' then scan (i + 1)
    else
      let payload = Buffer.create 8 in
      let rec collect j =
        if j + 2 < n && host.[j] = '%' then begin
          let high =
            match digit_value host.[j + 1] with
            | Some digit when digit < 16 -> digit
            | _ -> 0
          in
          let low =
            match digit_value host.[j + 2] with
            | Some digit when digit < 16 -> digit
            | _ -> 0
          in
          Buffer.add_char payload (Char.chr ((high * 16) + low));
          collect (j + 3)
        end else j
      in
      let next = collect i in
      valid_utf8 (Buffer.contents payload) && scan next
  in
  scan 0

(* Native strings are byte sequences and can carry malformed UTF-8 through
   importers; Melange strings are already JavaScript Unicode text. *)
let valid_raw_host_text (host : string) : bool =
  Sys.backend_type = Other "Melange" || valid_utf8 host

(* Special-scheme and file hosts are percent-decoded and UTF-8 validated
   before host character and IPv4 validation. *)
let valid_domain_host ~(ipv6 : bool) (host : string) : bool =
  match percent_decode_host host with
  | None -> false
  | Some decoded ->
      valid_raw_host_text host
      && valid_encoded_utf8_sequences host
      && (ipv6
          || (not (String.exists is_forbidden_domain_char decoded))
             && valid_ipv4_host decoded)

(* authority = the part before the next / ? # (or \ for special/file schemes).
   Userinfo is permissive in `new URL`, so host validation starts after the
   final @; validating it as part of the host rejects valid master URLs. *)
let valid_authority (kind : authority_kind) (authority : string) : bool =
  let has_userinfo = str_contains authority "@" in
  if kind = File_authority && has_userinfo then false
  else
    let host_port =
      match String.rindex_opt authority '@' with
      | Some i -> String.sub authority (i + 1) (String.length authority - i - 1)
      | None -> authority
    in
    match split_host_port host_port with
    | None -> false
    | Some (host, port, is_ipv6) ->
        let host_valid =
          if kind = Opaque_authority then
            not (String.exists is_forbidden_host_char host)
          else valid_domain_host ~ipv6:is_ipv6 host
        in
        if not host_valid then false
        else if kind = File_authority && port <> None then false
        else if host = "" && (kind = Special_authority || authority <> "") then false
        else
          (match port with
           | None -> true
           | Some port -> valid_port port)

let drop_leading_special_slashes (s : string) : string =
  let n = String.length s in
  let i = ref 0 in
  while !i < n && (s.[!i] = '/' || s.[!i] = '\\') do incr i done;
  String.sub s !i (n - !i)

let windows_drive_authority (authority : string) : bool =
  String.length authority = 2
  && is_scheme_start authority.[0]
  && (authority.[1] = ':' || authority.[1] = '|')

let starts_two_file_slashes (s : string) : bool =
  let is_slash c = c = '/' || c = '\\' in
  String.length s >= 2 && is_slash s.[0] && is_slash s.[1]

let take_authority ?(special = false) (s : string) : string =
  let n = String.length s in
  let i = ref 0 in
  while !i < n && s.[!i] <> '/' && s.[!i] <> '?' && s.[!i] <> '#'
        && not (special && s.[!i] = '\\')
  do incr i done;
  String.sub s 0 !i

let url_parse (s : string) : url_parse option =
  let n0 = String.length s in
  let lo = ref 0 and hi = ref (n0 - 1) in
  while !lo < n0 && Char.code s.[!lo] <= 0x20 do incr lo done;
  while !hi >= !lo && Char.code s.[!hi] <= 0x20 do decr hi done;
  let b = Buffer.create (!hi - !lo + 1) in
  for k = !lo to !hi do
    match s.[k] with '\t' | '\n' | '\r' -> () | c -> Buffer.add_char b c
  done;
  let t = Buffer.contents b in
  match String.index_opt t ':' with
  | None -> None
  | Some i ->
      let scheme = String.sub t 0 i in
      let valid_scheme =
        String.length scheme > 0
        && is_scheme_start scheme.[0]
        && String.for_all is_scheme_char scheme
      in
      if not valid_scheme then None
      else
        let scheme = Unicode.lowercase scheme in
        let rest = String.sub t (i + 1) (String.length t - i - 1) in
        if List.mem scheme special_schemes then
          let authority = take_authority ~special:true (drop_leading_special_slashes rest) in
          if authority = "" || not (valid_authority Special_authority authority)
          then None
          else Some { scheme; rest }
        else if scheme = "file" && starts_two_file_slashes rest then
          let authority =
            take_authority ~special:true
              (String.sub rest 2 (String.length rest - 2))
          in
          (* `file:` allows an empty host but forbids credentials and ports. *)
          if authority = ""
             || windows_drive_authority authority
             || valid_authority File_authority authority
          then Some { scheme; rest }
          else None
        else if str_starts_with rest "//" then
          let authority =
            take_authority (String.sub rest 2 (String.length rest - 2))
          in
          (* Non-special schemes allow an empty opaque host. *)
          if authority = "" || valid_authority Opaque_authority authority
          then Some { scheme; rest }
          else None
        else Some { scheme; rest }

let url_parses (s : string) : bool = Option.is_some (url_parse s)

let url (s : string) : bool =
  (* common-util/url? — `new URL(s).origin` ∉ #{nil "null"}: only the
     special schemes produce a real origin — file/data/javascript and
     every non-special scheme give "null" — except blob: which inherits
     the inner URL's origin. *)
  match url_parse s with
  | Some p ->
      List.mem p.scheme special_schemes
      || (p.scheme = "blob"
          &&
          match url_parse p.rest with
          | Some inner -> List.mem inner.scheme special_schemes
          | None -> false)
  | None -> false

let namespace_page (page_name : string option) : bool =
  match page_name with
  | Some s ->
    str_contains s namespace_char
    && Unicode.trim s <> namespace_char
    && not (str_starts_with s "../")
    && not (str_starts_with s "./")
    && not (url s)
  | None -> false

let split_on_char (sep : char) (s : string) : string list =
  String.split_on_char sep s

let get_last_part (page_name : string) : string =
  if namespace_page (Some page_name) then
    match List.rev (split_on_char '/' page_name) with
    | h :: _ -> h
    | [] -> page_name
  else page_name

(* text/get-nested-page-name — [[a/b]] inner page inside page-ref markup *)
let get_nested_page_name (s : string) : string option =
  (* text/get-nested-page-name — first match of /\[\[([^\[\]]+)\]\]/ *)
  let n = String.length s in
  let rec find_open i =
    if i + 1 >= n then None
    else if s.[i] = '[' && s.[i + 1] = '[' then
      (match find_close (i + 2) with
       | Some j -> Some (String.sub s (i + 2) (j - i - 2))
       | None -> None)
    else find_open (i + 1)
  and find_close i =
    if i + 1 >= n then None
    else if s.[i] = '[' then None
    else if s.[i] = ']' && s.[i + 1] = ']' then Some i
    else find_close (i + 1)
  in
  find_open 0

let split_last (sep : string) (s : string) : string * string option =
  (* common-util/split-last — splits at the LAST occurrence of sep *)
  let n = String.length sep in
  let rec last i =
    if i < 0 then -1
    else if i + n <= String.length s && String.sub s i n = sep then i
    else last (i - 1)
  in
  let j = last (String.length s - n) in
  if j = -1 then (s, None)
  else (String.sub s 0 j, Some (String.sub s (j + n) (String.length s - j - n)))

let split_namespace_pages (page_name : string) : string list =
  (* common-util/split-namespace-pages — "a/b/c" -> ["a"; "a/b"; "a/b/c"] *)
  let parts = List.filter (fun p -> Unicode.trim p <> "") (split_on_char '/' page_name) in
  let rec go acc prefix = function
    | [] -> List.rev acc
    | p :: rest ->
      let cur = if prefix = "" then p else prefix ^ "/" ^ p in
      go (cur :: acc) cur rest
  in
  go [] "" parts
