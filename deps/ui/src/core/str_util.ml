(* Shared string helpers — substring search, prefix/suffix tests, trim
   and substitution that used to be hand-rolled per file.

   Every comparison here is a byte-compare loop, never [String.sub]:
   under Melange [String.sub] materializes the whole string as a
   char-code array before slicing, so a per-position sub-compare is
   O(len s) per position — quadratic on buffer-scale scans. *)

(* byte-wise equality of [pat] against s[i, i+len pat) — no allocation *)
let rec byte_eq_from s i pat k n =
  k = n
  || (String.unsafe_get s (i + k) = String.unsafe_get pat k
      && byte_eq_from s i pat (k + 1) n)

let starts_at s i pat =
  let n = String.length pat in
  i >= 0 && i + n <= String.length s && byte_eq_from s i pat 0 n

let page_ref_close (s : string) i =
  let n = String.length s in
  let rec go depth i =
    if i + 1 >= n then None
    else if s.[i] = '[' && s.[i + 1] = '[' then go (depth + 1) (i + 2)
    else if s.[i] = ']' && s.[i + 1] = ']' then
      if depth = 0 then Some i else go (depth - 1) (i + 2)
    else go depth (i + 1)
  in
  go 0 i

(* index of needle from position i *)
let index_from s i sub =
  let n = String.length s and m = String.length sub in
  if m = 0 then Some i
  else if i < 0 || i + m > n then None
  else
    let c0 = String.unsafe_get sub 0 in
    let rec match_rest j k =
      k = m
      || (String.unsafe_get s (j + k) = String.unsafe_get sub k
          && match_rest j (k + 1))
    in
    let rec find j =
      if j + m > n then None
      else if String.unsafe_get s j <> c0 then find (j + 1)
      else if match_rest j 1 then Some j
      else find (j + 1)
    in
    find i

(* naive O(n*m) substring search; needles here are a few chars so the
   constant factor beats String.search-style machinery *)
let contains hay needle = index_from hay 0 needle <> None

let contains_ci hay needle =
  let h = String.lowercase_ascii hay and n = String.lowercase_ascii needle in
  contains h n

let index_of s sub = index_from s 0 sub

(* Bound native text reflow without splitting a logical line. *)
let flow_lines = 32

let long_multiline s =
  let rec scan start remaining =
    remaining = 0 ||
    match String.index_from_opt s start '\n' with
    | None -> false
    | Some stop -> scan (stop + 1) (remaining - 1)
  in
  scan 0 flow_lines

let index_ci hay needle =
  let h = String.lowercase_ascii hay and n = String.lowercase_ascii needle in
  index_of h n

let starts_with s prefix = starts_at s 0 prefix

let ends_with s suf =
  let ls = String.length s and lf = String.length suf in
  ls >= lf && starts_at s (ls - lf) suf

let starts_at_ci s i prefix =
  let n = String.length prefix in
  i >= 0 && i + n <= String.length s
  &&
  let rec go k =
    k = n
    || (Char.lowercase_ascii (String.unsafe_get s (i + k))
        = Char.lowercase_ascii (String.unsafe_get prefix k)
        && go (k + 1))
  in
  go 0

let starts_with_ci s prefix = starts_at_ci s 0 prefix

(* leading whitespace: space, tab, CR *)
let ltrim s =
  let n = String.length s in
  let rec go i =
    if i < n && (s.[i] = ' ' || s.[i] = '\t' || s.[i] = '\r') then
      go (i + 1)
    else i
  in
  String.sub s (go 0) (n - go 0)

(* space, tab and newline on both ends (String.trim plus \r/\f coverage
   is a superset callers never relied on) *)
let trim = String.trim

type source_fence =
  { marker_end : int
  ; body_start : int
  ; body_end : int
  ; stop : int
  ; markdown : bool
  }

(* Match three-character Markdown delimiters and annotated closing lines.
   Keep different markers literal so example links stay out of metadata. *)
let source_fence_at s i =
  let n = String.length s in
  if i >= n || (i > 0 && s.[i - 1] <> '\n') then None
  else
    let indent c = c = ' ' || c = '\t' in
    let rec skip_indent j =
      if j < n && indent s.[j] then skip_indent (j + 1) else j
    in
    let line_end j = Option.value (String.index_from_opt s j '\n') ~default:n in
    let org_at j token =
      let len = String.length token in
      let rec matches k =
        k = len || (Char.lowercase_ascii s.[j + k] = token.[k] && matches (k + 1))
      in
      j + len <= n && matches 0
      && (j + len = n ||
          match s.[j + len] with ' ' | '\t' | '\r' | '\n' -> true | _ -> false)
    in
    let first = skip_indent i in
    let markdown marker = Some (first + 3, Some marker, fun j -> starts_at s j marker) in
    let opener =
      if starts_at s first "```" then markdown "```"
      else if starts_at s first "~~~" then markdown "~~~"
      else if org_at first "#+begin_src" then
        Some (first + String.length "#+begin_src", None,
              fun j -> org_at j "#+end_src")
      else None
    in
    match opener with
    | None -> None
    | Some (marker_end, marker, closes) ->
        let header_end = line_end marker_end in
        if header_end = n then None
        else
          let body_start = header_end + 1 in
          let rec close line =
            if line >= n then None
            else
              let ending = line_end line in
              if closes (skip_indent line) then Some (line, min n (ending + 1))
              else close (ending + 1)
          in
          let markdown = Option.is_some marker in
          match close body_start with
          | Some (body_end, stop) ->
              Some { marker_end; body_start; body_end; stop; markdown }
          | None ->
              (* An inline span can also start a line with triple markers.
                 An unterminated source header can still be edited. *)
              let inline_span = match marker with
                | None -> false
                | Some marker ->
                    match index_from s marker_end marker with
                    | Some j -> j < header_end
                    | None -> false
              in
              if inline_span then None
              else Some { marker_end; body_start; body_end = n; stop = n; markdown }

(* #+BEGIN_SRC lang\n...\n#+END_SRC or a markdown ```lang\n...\n``` fence —
   code block; plain pre.CodeMirror-line fallback (real CodeMirror mount
   is a separate editor concern). *)
let src_block_with_save s =
  let sub s off len = Js.String.slice ~start:off ~end_:(off + len) s in
  let finish markdown_fence prefix_end body s =
    let prefix = String.sub s 0 prefix_end in
    let suffix_start = prefix_end + String.length body in
    let suffix =
      String.sub s suffix_start (String.length s - suffix_start)
    in
    let drop_prefix n = String.sub suffix n (String.length suffix - n) in
    let line_separator, suffix =
      if markdown_fence && String.starts_with ~prefix:"\r\n" suffix then
        "\r\n", drop_prefix 2
      else if String.starts_with ~prefix:"\n" suffix then
        "\n", drop_prefix 1
      else if markdown_fence && String.ends_with ~suffix:"\r\n" prefix then
        "\r\n", suffix
      else "\n", suffix
    in
    let save_source value =
      let value =
        (* A one-line source has no separator of its own. Use the
           enclosing Markdown fence's separator for newly added lines. *)
        if line_separator = "\r\n" && not (String.contains body '\n')
           && String.contains value '\n' then begin
          let buffer = Buffer.create (String.length value) in
          String.iteri (fun i c ->
            if c = '\n' && (i = 0 || value.[i - 1] <> '\r') then
              Buffer.add_char buffer '\r';
            Buffer.add_char buffer c) value;
          Buffer.contents buffer
        end else value
      in
      let separator =
        if value = "" then ""
        else if suffix <> "" && markdown_fence then line_separator
        else if suffix = ""
             || (String.length value > 0 && value.[String.length value - 1] = '\n')
        then ""
        else "\n"
      in
      prefix ^ value ^ separator ^ suffix
    in
    save_source
  in
  match source_fence_at s 0 with
  | None -> None
  | Some fence ->
      let { marker_end; body_start; body_end; stop; markdown } = fence in
      let lang = String.trim (sub s marker_end (body_start - marker_end - 1)) in
      let n = String.length s in
      let source_end =
        if markdown && body_end < n && body_end > body_start && s.[body_end - 1] = '\n' then
          if body_end - 1 > body_start && s.[body_end - 2] = '\r'
          then body_end - 2 else body_end - 1
        else body_end
      in
      let body = sub s body_start (source_end - body_start) in
      let trailing = sub s stop (n - stop) in
      Some (lang, body, finish markdown body_start body s, trailing)

type footnote_definition =
  { name : string
  ; body : string
  ; source_start : int
  ; source_stop : int
  }

let footnote_parts source =
  let definition line =
    if not (starts_with line "[^") then None
    else match String.index_from_opt line 2 ']' with
      | Some stop when stop > 2 && stop + 1 < String.length line && line.[stop + 1] = ':' ->
          Some (String.sub line 2 (stop - 2),
                String.trim (String.sub line (stop + 2) (String.length line - stop - 2)))
      | _ -> None in
  let next offset line = offset + String.length line + 1 in
  let rec continuation offset body = function
    | line :: rest when starts_with line "    " ->
        continuation (next offset line) (String.sub line 4 (String.length line - 4) :: body) rest
    | line :: rest when starts_with line "\t" ->
        continuation (next offset line) (String.sub line 1 (String.length line - 1) :: body) rest
    | rest -> String.concat "\n" (List.rev body), offset, rest in
  let rec trim_tail = function
    | line :: rest when String.trim line = "" -> trim_tail rest
    | lines -> lines in
  let rec collect offset body definitions = function
    | [] -> String.concat "\n" (List.rev (trim_tail body)), List.rev definitions
    | line :: rest as lines ->
        match source_fence_at source offset with
        | Some fence -> copy_fence fence.stop offset body definitions lines
        | None ->
            let after_line = next offset line in
            match definition line with
            | Some (name, first) ->
                let value, source_stop, rest = continuation after_line [first] rest in
                let note = {name; body = value; source_start = offset; source_stop} in
                collect source_stop body (note :: definitions) rest
            | None -> collect after_line (line :: body) definitions rest
  and copy_fence stop offset body definitions = function
    | line :: rest when offset < stop ->
        copy_fence stop (next offset line) (line :: body) definitions rest
    | rest -> collect offset body definitions rest in
  if not (String.contains source '^') || source_fence_at source 0 <> None then source, []
  else collect 0 [] [] (String.split_on_char '\n' source)

let replace_all s ~pat ~rep =
  let n = String.length s and m = String.length pat in
  if m = 0 then s
  else
    let buf = Buffer.create n in
    let rec go i =
      if i + m <= n && starts_at s i pat then (
        Buffer.add_string buf rep;
        go (i + m))
      else if i < n then (
        Buffer.add_char buf s.[i];
        go (i + 1))
    in
    go 0;
    Buffer.contents buf

(* The closing delimiter belongs to the Markdown link, while balanced
   parentheses belong to its destination. Keep the original source end
   separate from the unescaped URL used for navigation. *)
let markdown_destination s start =
  let sub s off len = Js.String.slice ~start:off ~end_:(off + len) s in
  let n = String.length s in
  let escaped = Buffer.create 16 in
  let rec scan segment i depth =
    if i >= n then None else
    match s.[i] with
    | '\\' when i + 1 < n && List.mem s.[i + 1] ['('; ')'; '\\'] ->
        Buffer.add_string escaped (sub s segment (i - segment));
        Buffer.add_char escaped s.[i + 1];
        scan (i + 2) (i + 2) depth
    | '\n' | '\r' -> None
    | '[' when i = start && starts_at s start "[[" ->
        (match index_from s (start + 2) "]]" with
         | Some close -> scan segment (close + 2) depth
         | None -> None)
    | '(' -> scan segment (i + 1) (depth + 1)
    | ')' when depth > 0 -> scan segment (i + 1) (depth - 1)
    | ')' ->
        let tail = sub s segment (i - segment) in
        let url = if segment = start then tail else Buffer.contents escaped ^ tail in
        Some (url, i)
    | _ -> scan segment (i + 1) depth in
  scan start start 0

let escape_markdown_destination url =
    if not (String.contains url '(' || String.contains url ')' || String.contains url '\\') then url
    else match markdown_destination (url ^ ")") 0 with
    | Some (parsed, _) when parsed = url -> url
    | _ ->
        let escape c text =
          String.split_on_char c text |> String.concat ("\\" ^ String.make 1 c) in
        url |> escape '\\' |> escape '(' |> escape ')'

let is_url s =
  let t = String.trim s in
  starts_with t "http://" || starts_with t "https://"

let markdown_link ~label url =
  "[" ^ label ^ "](" ^ escape_markdown_destination url ^ ")"

(* "\"en\"" -> "en" — storage values are edn-ish strings *)
(* "ws://host///" -> "ws://host" *)
let strip_trailing_slashes s =
  let n = String.length s in
  let j = ref n in
  while !j > 0 && s.[!j - 1] = '/' do
    decr j
  done;
  String.sub s 0 !j

(* binary string -> Uint8Array — the Js.Typed_array stub makes this
   identical source compile on both platforms (Bytes.t on native) *)
let binary_to_u8 (s : string) : Js.Typed_array.Uint8Array.t =
  let u8 = Js.Typed_array.Uint8Array.fromLength (String.length s) in
  String.iteri
    (fun i c -> Js.Typed_array.Uint8Array.unsafe_set u8 i (Char.code c))
    s;
  u8

(* Relative to a selected directory or the assets root of a backup. *)
let valid_relative_path path =
  not (String.exists (function '\\' | '\000' -> true | _ -> false) path)
  && not (String.length path > 1 && path.[1] = ':')
  && List.for_all (fun part -> part <> "" && part <> "." && part <> "..")
       (String.split_on_char '/' path)
