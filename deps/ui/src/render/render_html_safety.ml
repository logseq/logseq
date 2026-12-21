(* HTML fragments rendered from user content need the same trust boundary
   as the upstream DOMPurify pass. The parser in this tree does not create
   SVG/MathML namespaces, so the HTML tag allowlist intentionally excludes
   those grammars; their harmless child text is still preserved by callers. *)

let allowed_tags =
  [ "a"; "abbr"; "address"; "area"; "article"; "aside"; "audio"; "b"
  ; "bdi"; "bdo"; "blockquote"; "br"; "button"; "canvas"; "caption"
  ; "cite"; "code"; "col"; "colgroup"; "data"; "datalist"; "dd"; "del"
  ; "details"; "dfn"; "div"; "dl"; "dt"; "em"; "fieldset"; "figcaption"
  ; "figure"; "footer"; "form"; "h1"; "h2"; "h3"; "h4"; "h5"; "h6"
  ; "header"; "hr"; "i"; "iframe"; "img"; "input"; "ins"; "kbd"; "label"
  ; "legend"; "li"; "main"; "map"; "mark"; "meter"; "nav"; "noscript"
  ; "ol"; "optgroup"; "option"; "output"; "p"; "pre"; "progress"; "q"
  ; "rb"; "rp"; "rt"; "rtc"; "ruby"; "s"; "samp"; "section"; "select"
  ; "small"; "source"; "span"; "strong"; "sub"; "summary"; "sup"; "table"
  ; "tbody"; "td"; "textarea"; "tfoot"; "th"; "thead"; "time"; "tr"
  ; "track"; "u"; "ul"; "var"; "video"; "wbr"
  (* Static SVG subset shared with Logseq_el. Script-capable and
     reference-loading SVG tags such as use, image, foreignObject and
     animation elements stay outside the allowlist. *)
  ; "svg"; "path"; "circle"; "rect"; "line"; "polyline"; "polygon"; "g"
  ; "defs"; "ellipse"; "tspan"; "text" ]

let opaque_dropped_tags =
  [ "script"; "style"; "template"; "object"; "embed"; "iframe"; "noscript" ]

let allowed_tag tag = List.mem tag allowed_tags
let drops_contents tag = List.mem tag opaque_dropped_tags

let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r'

let numeric_entity entity =
  let n = String.length entity in
  if n < 2 || entity.[0] <> '#' then None
  else
    let base, start =
      if n > 2 && (entity.[1] = 'x' || entity.[1] = 'X') then 16, 2
      else 10, 1
    in
    let rec parse i value =
      if i = n then
        if value <> 0 && Uchar.is_valid value then Some value else None
      else
        let digit =
          match entity.[i] with
          | '0' .. '9' as c -> Char.code c - Char.code '0'
          | 'a' .. 'f' as c -> Char.code c - Char.code 'a' + 10
          | 'A' .. 'F' as c -> Char.code c - Char.code 'A' + 10
          | _ -> -1
        in
        if digit < 0 || digit >= base || value > (0x10FFFF - digit) / base then None
        else parse (i + 1) (value * base + digit)
    in
    if start = n then None else parse start 0

let decode_entities s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let add_entity entity =
    match entity with
    | "amp" -> Buffer.add_char b '&'; true
    | "lt" -> Buffer.add_char b '<'; true
    | "gt" -> Buffer.add_char b '>'; true
    | "quot" -> Buffer.add_char b '"'; true
    | "apos" -> Buffer.add_char b '\''; true
    | "nbsp" -> Ui_unicode.add_scalar b 0xA0; true
    | "colon" -> Buffer.add_char b ':'; true
    | "Tab" -> Buffer.add_char b '\t'; true
    | "NewLine" -> Buffer.add_char b '\n'; true
    | _ -> (
        match numeric_entity entity with
        | Some codepoint -> Ui_unicode.add_scalar b codepoint; true
        | None -> false)
  in
  let hex_digit c =
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  in
  let decimal_digit c = c >= '0' && c <= '9' in
  let numeric_reference i =
    (* HTML consumes numeric character references even when the semicolon
       is missing; treat them the same before looking for URL schemes. *)
    if i + 2 >= n || s.[i + 1] <> '#' then None
    else
      let hex = i + 2 < n && (s.[i + 2] = 'x' || s.[i + 2] = 'X') in
      let digit = if hex then hex_digit else decimal_digit in
      let first = if hex then i + 3 else i + 2 in
      let rec last j = if j < n && digit s.[j] then last (j + 1) else j in
      let stop = last first in
      if stop = first then None
      else
        let entity = String.sub s (i + 1) (stop - i - 1) in
        match numeric_entity entity with
        | Some codepoint ->
            let next = if stop < n && s.[stop] = ';' then stop + 1 else stop in
            Some (codepoint, next)
        | None -> None
  in
  let rec go i =
    if i < n then begin
      if s.[i] = '&' then begin
        match numeric_reference i with
        | Some (codepoint, next) ->
            Ui_unicode.add_scalar b codepoint;
            go next
        | None ->
            let rec find_semi j =
              if j >= n || is_ws s.[j] || s.[j] = '&' || s.[j] = '<' then -1
              else if s.[j] = ';' then j
              else find_semi (j + 1)
            in
            let j = find_semi (i + 1) in
            if j > 0 && add_entity (String.sub s (i + 1) (j - i - 1)) then go (j + 1)
            else begin
              Buffer.add_char b s.[i];
              go (i + 1)
            end
      end
      else begin
        Buffer.add_char b s.[i];
        go (i + 1)
      end
    end
  in
  go 0;
  Buffer.contents b

let compact_ascii_controls s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      let code = Char.code c in
      if code > 32 && code <> 127 then Buffer.add_char b c)
    s;
  Buffer.contents b

let scheme_of value =
  match String.index_opt value ':' with
  | None -> None
  | Some colon ->
      let prefix = String.sub value 0 colon in
      let compact = compact_ascii_controls (String.lowercase_ascii prefix) in
      if compact = "" then None else Some compact

let starts_with s prefix =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

let trim_ascii_controls value =
  let control c = Char.code c <= 32 || Char.code c = 127 in
  let n = String.length value in
  let rec first i = if i < n && control value.[i] then first (i + 1) else i in
  let rec last i = if i >= 0 && control value.[i] then last (i - 1) else i in
  let start = first 0 and stop = last (n - 1) in
  if stop < start then "" else String.sub value start (stop - start + 1)

let data_payload value =
  let value = String.lowercase_ascii (trim_ascii_controls value) in
  if starts_with value "data:" then
    let media_type =
      let rest = String.sub value 5 (String.length value - 5) in
      match String.index_opt rest ',' with
      | None -> rest
      | Some comma ->
          let meta = String.sub rest 0 comma in
          (match String.index_opt meta ';' with
           | None -> meta
           | Some semi -> String.sub meta 0 semi)
    in
    Some media_type
  else None

let data_url_allowed ~tag value =
  match data_payload value with
  | None -> false
  | Some media_type -> (
      let image =
        List.mem media_type
          [ "image/gif"; "image/jpeg"; "image/png"; "image/webp"
          ; "image/avif"; "image/bmp"; "image/x-icon" ]
      in
      let media =
        starts_with media_type "video/" || starts_with media_type "audio/"
      in
      match tag with
      | "img" -> image
      | "audio" | "video" | "source" | "track" -> media
      | _ -> false)

let uri_attr = function
  | "href" | "src" | "xlink:href" | "formaction" | "action" | "poster"
  | "cite" | "background" | "data" | "codebase" | "archive" | "longdesc"
  | "dynsrc" | "lowsrc" | "ping" -> true
  | _ -> false

let safe_uri ~tag value =
  match scheme_of value with
  | Some ("javascript" | "vbscript") -> false
  | Some "data" -> data_url_allowed ~tag value
  | _ -> true

let compact_scheme_text s =
  compact_ascii_controls (String.lowercase_ascii s)

let contains_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec loop i =
    if i + m > n then false
    else if String.sub s i m = sub then true
    else loop (i + 1)
  in
  m = 0 || loop 0

let safe_srcset value =
  let compact = compact_scheme_text value in
  compact <> ""
  && not (contains_sub compact "javascript:")
  && not (contains_sub compact "vbscript:")
  && not (contains_sub compact "data:text/html")

let safe_style value =
  let compact = compact_scheme_text value in
  not (contains_sub compact "javascript:")
  && not (contains_sub compact "vbscript:")
  && not (contains_sub compact "expression(")

let valid_attr_name name =
  let invalid c =
    let code = Char.code c in
    code <= 32 || code = 127 || List.mem c [ '<'; '>'; '/'; '='; '"'; '\'' ]
  in
  name <> "" && not (String.exists invalid name)

let event_attr name =
  String.length name > 2 && name.[0] = 'o' && name.[1] = 'n'

let output_attr_name name =
  (* HTML parsing adjusts these SVG attribute names to their canonical
     mixed-case spelling; other HTML/native consumers expect lowercase. *)
  match name with
  | "viewbox" -> "viewBox"
  | "preserveaspectratio" -> "preserveAspectRatio"
  | "pathlength" -> "pathLength"
  | "textlength" -> "textLength"
  | "lengthadjust" -> "lengthAdjust"
  | _ -> name

let sanitize_attr ~tag (raw_name, raw_value) =
  let trimmed_name = String.trim raw_name in
  let name = String.lowercase_ascii trimmed_name in
  let value = decode_entities raw_value in
  if
    valid_attr_name name && not (event_attr name) && name <> "srcdoc"
    && (not (uri_attr name) || safe_uri ~tag value)
    && (name <> "srcset" || safe_srcset value)
    && (name <> "style" || safe_style value)
  then Some (output_attr_name name, value)
  else None

let sanitize_attrs ~tag attrs =
  List.filter_map (sanitize_attr ~tag) attrs
