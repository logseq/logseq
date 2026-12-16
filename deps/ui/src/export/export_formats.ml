(* Line-based OPML/HTML export of the worker's exported block content —
   subset port of cljs handler/export/{opml,html}.cljs, which walk the
   mldoc AST. mldoc is native-only so it cannot link into the Melange
   UI; this walks the exported markdown text instead: each "- " bullet
   is an item and leading indentation gives the nesting level. *)

(* cljs-time's UTC DateTime string has no milliseconds or timezone suffix. *)
let filename ms ext =
  let timestamp =
    String.sub (Js.Date.toISOString (Js.Date.fromFloat ms)) 0 19
    |> String.to_seq
    |> Seq.filter (fun c -> c <> '-' && c <> ':')
    |> String.of_seq
  in
  Printf.sprintf "logseq_%s.%s" timestamp ext

type content_part =
  | Paragraph_part of string list
  | Footnote_part of string * string * string list

type node = {
  text : string;
  parts : content_part list;
  kids : node list;
}

type item = {
  level : int;
  text : string;
  parts : content_part list;
}

type pending_item = {
  p_level : int;
  p_head : string;
  p_parts : content_part list;
  p_current : string list;
  p_current_footnote : (string * string * string list) option;
}

let footnote_definition_close s pos =
  let n = String.length s in
  if pos + 2 < n && s.[pos] = '[' && s.[pos + 1] = '^' then begin
    let rec close i =
      if i >= n then -1 else if s.[i] = ']' then i else close (i + 1)
    in
    let close = close (pos + 2) in
    if close > pos + 2 && close + 1 < n && s.[close + 1] = ':' then close
    else -1
  end
  else -1

let footnote_definition_parts s =
  let close = footnote_definition_close s 0 in
  if close < 0 then None
  else
    let name = String.sub s 2 (close - 2) in
    let first =
      Str_util.trim (String.sub s (close + 2) (String.length s - close - 2))
    in
    Some (name, first)

(* mldoc represents a leading markdown ATX marker as a Heading node whose
   title no longer contains the hashes or separating whitespace. *)
let strip_heading_marker s =
  let n = String.length s in
  let rec hashes i = if i < n && s.[i] = '#' then hashes (i + 1) else i in
  let count = hashes 0 in
  let is_blank c = c = ' ' || c = '\t' in
  let rec blanks i = if i < n && is_blank s.[i] then blanks (i + 1) else i in
  if count > 0 && (count = n || is_blank s.[count]) then
    let start = blanks count in
    String.sub s start (n - start)
  else s

let org_block_begin line =
  let len = String.length line in
  let rec text_start i =
    if i < len && (line.[i] = ' ' || line.[i] = '\t') then text_start (i + 1)
    else i
  in
  let start = text_start 0 in
  let start, bullet_head =
    if
      start + 1 < len && line.[start] = '-' && line.[start + 1] = ' '
    then (text_start (start + 2), true)
    else (start, false)
  in
  let prefix = "#+begin_" in
  let prefix_len = String.length prefix in
  if start + prefix_len <= len then begin
    let candidate =
      String.lowercase_ascii (String.sub line start prefix_len)
    in
    if candidate = prefix then begin
      let rec name_stop i =
        if
          i < len
          && ((line.[i] >= 'a' && line.[i] <= 'z')
              || (line.[i] >= 'A' && line.[i] <= 'Z')
              || line.[i] = '_' || line.[i] = '-')
        then name_stop (i + 1)
        else i
      in
      let stop = name_stop (start + prefix_len) in
      if stop > start + prefix_len then
        Some
          ( String.lowercase_ascii
              (String.sub line (start + prefix_len) (stop - start - prefix_len))
          , bullet_head )
      else None
    end
    else None
  end
  else None

let org_block_end name line =
  let marker = "#+end_" ^ name in
  let trimmed = String.lowercase_ascii (Str_util.trim line) in
  trimmed = marker
  || (String.length trimmed > String.length marker
      && String.sub trimmed 0 (String.length marker) = marker
      &&
      match trimmed.[String.length marker] with
      | ' ' | '\t' -> true
      | _ -> false)

let ignored_org_block name =
  not (List.mem name [ "quote"; "src"; "example" ])

let blank_prefix_length line =
  let len = String.length line in
  let rec scan i =
    if i < len && (line.[i] = ' ' || line.[i] = '\t') then scan (i + 1) else i
  in
  scan 0

let bullet_indent line =
  let len = String.length line in
  let indent = blank_prefix_length line in
  if
    indent < len && line.[indent] = '-'
    && (indent + 1 = len || line.[indent + 1] = ' ')
  then Some indent
  else None

let line_context_level line =
  (* Store an exclusive boundary. A bullet head belongs to the bullet at its
     own indentation, while continuation text belongs to the enclosing item:
     a dash-prefixed literal at the same visual indentation is content, not a
     sibling bullet. *)
  match bullet_indent line with
  | Some indent -> indent + 1
  | None -> blank_prefix_length line

let bullet_boundary line level =
  match bullet_indent line with
  | Some indent -> indent < level
  | None -> false

let fence_token line =
  let len = String.length line in
  let start = blank_prefix_length line in
  let start =
    if start + 1 < len && line.[start] = '-' && line.[start + 1] = ' ' then
      blank_prefix_length (String.sub line (start + 2) (len - start - 2))
      + start + 2
    else start
  in
  if start >= len || (line.[start] <> '`' && line.[start] <> '~') then None
  else begin
    let marker = line.[start] in
    let rec marker_end i =
      if i < len && line.[i] = marker then marker_end (i + 1) else i
    in
    let stop = marker_end start in
    let count = stop - start in
    if count < 3 then None
    else begin
      let rest = Str_util.trim (String.sub line stop (len - stop)) in
      (* Backtick fence info strings cannot contain another backtick; such a
         leading run is inline code instead of a block fence. *)
      if marker = '`' && String.contains rest '`' then None
      else Some (marker, count, rest = "")
    end
  end

(* Return the fence state after consuming [line], and whether the line is the
   fence boundary or fence content whose inline text must be left untouched. *)
let advance_fence_state state line =
  match state with
  | Some (marker, marker_len, level) ->
      if bullet_boundary line level then (None, false)
      else (
        match fence_token line with
        | Some (close_marker, close_len, true)
          when close_marker = marker && close_len >= marker_len ->
            (None, true)
        | _ -> (state, true))
  | None -> (
      match fence_token line with
      | Some (marker, marker_len, _) ->
          (Some (marker, marker_len, line_context_level line), true)
      | None -> (None, false))

(* cljs export ignores CommentBlock, Custom, Export and related mldoc block
   forms. Keep the bullet itself when the opening marker is the block head. *)
let strip_ignored_org_blocks content =
  let lines = Array.of_list (String.split_on_char '\n' content) in
  let count = Array.length lines in
  let removals = Array.make count false in
  let replace_with_bullet = Array.make count false in
  let fence_state = ref None in
  let protected_org_block = ref None in
  let rec scan i =
    if i < count then begin
      let line = lines.(i) in
      match !protected_org_block with
      | Some (protected_name, protected_level) ->
          if bullet_boundary line protected_level then begin
            protected_org_block := None;
            scan i
          end
          else begin
            if org_block_end protected_name line then protected_org_block := None;
            scan (i + 1)
          end
      | None ->
          let next_fence_state, in_fence = advance_fence_state !fence_state line in
          fence_state := next_fence_state;
          if in_fence then scan (i + 1)
          else
            match org_block_begin line with
            | Some (name, _) when not (ignored_org_block name) ->
                if name <> "quote" then
                  protected_org_block := Some (name, line_context_level line);
                scan (i + 1)
            | Some (name, bullet_head) -> (
                let rec find_close j =
                  if j >= count then -1
                  else if org_block_end name lines.(j) then j
                  else find_close (j + 1)
                in
                match find_close (i + 1) with
                | -1 -> scan (i + 1)
                | close ->
                    removals.(i) <- true;
                    replace_with_bullet.(i) <- bullet_head;
                    for j = i + 1 to close do
                      removals.(j) <- true
                    done;
                    scan (close + 1))
            | None -> scan (i + 1)
    end
  in
  scan 0;
  let kept = ref [] in
  for i = count - 1 downto 0 do
    if removals.(i) then begin
      if replace_with_bullet.(i) then begin
        let line = lines.(i) in
        let len = String.length line in
        let rec bullet_end j =
          if j < len && (line.[j] = ' ' || line.[j] = '\t') then bullet_end (j + 1)
          else if j + 1 < len && line.[j] = '-' && line.[j + 1] = ' ' then j + 1
          else j
        in
        let stop = bullet_end 0 in
        kept := String.sub line 0 stop :: !kept
      end
    end
    else kept := lines.(i) :: !kept
  done;
  String.concat "\n" !kept

let items_of_content ~indent_unit content =
  let u = String.length indent_unit in
  let end_paragraph p =
    match p.p_current with
    | [] -> p
    | current ->
        { p with
          p_parts = Paragraph_part (List.rev current) :: p.p_parts
        ; p_current = [] }
  in
  let end_footnote p =
    match p.p_current_footnote with
    | None -> p
    | Some (name, first, lines) ->
        { p with
          p_parts = Footnote_part (name, first, List.rev lines) :: p.p_parts
        ; p_current_footnote = None }
  in
  let end_current p = end_footnote (end_paragraph p) in
  let flush cur items =
    match cur with
    | None -> items
    | Some pending ->
        let pending = end_current pending in
        { level = pending.p_level
        ; text = pending.p_head
        ; parts = List.rev pending.p_parts }
        :: items
  in
  let start_footnote p name first =
    let p = end_current p in
    { p with p_current_footnote = Some (name, first, []) }
  in
  let go (items, cur) line =
    if Str_util.trim line = "" then
      (match cur with
       | Some p ->
           let p =
             match p.p_current_footnote with
             | Some _ -> end_footnote p
             | None -> p
           in
           (items, Some { p with p_current = "" :: p.p_current })
       | None -> (items, cur))
    else
      let n = String.length line in
      let rec lvl i k =
        if i + u <= n && String.sub line i u = indent_unit then
          lvl (i + u) (k + 1)
        else k
      in
      let level = lvl 0 0 in
      let after = String.sub line (level * u) (n - level * u) in
      let la = String.length after in
      if la = 1 && after.[0] = '-' then
        (* A bare bullet can still own indented continuation lines. Keep it
           pending until the next bullet or the end of the item stream. *)
        ( flush cur items
        , Some
            { p_level = level
            ; p_head = ""
            ; p_parts = []
            ; p_current = []
            ; p_current_footnote = None } )
      else if la >= 2 && String.sub after 0 2 = "- " then
        let head = String.sub after 2 (la - 2) in
        let text, current_footnote =
          match footnote_definition_parts head with
          | Some (name, first) -> ("", Some (name, first, []))
          | None -> (strip_heading_marker head, None)
        in
        ( flush cur items
        , Some
            { p_level = level
            ; p_head = text
            ; p_parts = []
            ; p_current = []
            ; p_current_footnote = current_footnote } )
      else
        match cur with
        | Some p ->
            let trimmed = Str_util.trim after in
            (match footnote_definition_parts trimmed with
             | Some (name, first) -> (items, Some (start_footnote p name first))
             | None ->
                 (match p.p_current_footnote with
                  | Some (name, first, lines) ->
                      ( items
                      , Some
                          { p with
                            p_current_footnote =
                              Some (name, first, Str_util.trim after :: lines) } )
                  | None ->
                      (items, Some { p with p_current = after :: p.p_current })))
        | None -> (items, cur)
  in
  let items, cur =
    List.fold_left go ([], None) (String.split_on_char '\n' content)
  in
  List.rev (flush cur items)

(* nodes at depth >= [depth]; children picked up by the deeper call *)
let rec nodes_at depth items =
  match items with
  | [] -> ([], [])
  | it :: rest ->
      if it.level < depth then ([], items)
      else
        let kids, rest' = nodes_at (it.level + 1) rest in
        let siblings, rest'' = nodes_at depth rest' in
        (({ text = it.text
          ; parts = it.parts
          ; kids }
          : node)
         :: siblings, rest'')

let tree_of_content ~indent_unit content =
  fst (nodes_at 0 (items_of_content ~indent_unit content))

(* mldoc headings are one-based: a root bullet is level 1. *)
let keep_only_level level roots =
  match level with
  | None -> roots
  | Some level ->
      if level <= 0 then []
      else
        let rec trim depth (n : node) =
          { n with
            kids =
              (if depth >= level then []
               else List.map (trim (depth + 1)) n.kids) }
        in
        List.map (trim 1) roots

let esc_text b s =
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | c -> Buffer.add_char b c)
    s

let html_text = Buffer.add_string

let esc_attr b s =
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | c -> Buffer.add_char b c)
    s

let pad b n = Buffer.add_string b (String.make (2 * n) ' ')

let escaped s pos =
  let rec count i acc =
    if i >= 0 && s.[i] = '\\' then count (i - 1) (acc + 1) else acc
  in
  (count (pos - 1) 0 land 1) = 1

let inline_math_close s pos =
  let n = String.length s in
  if
    pos + 3 < n && s.[pos] = '$' && s.[pos + 1] = '$'
    && s.[pos + 2] <> ' ' && not (escaped s pos)
  then begin
    let rec close i =
      if i + 1 >= n then -1
      else if s.[i] = '$' && s.[i + 1] = '$' && not (escaped s i) then i + 1
      else close (i + 1)
    in
    let close = close (pos + 2) in
    if close > pos + 3 && s.[close - 2] <> ' ' then close else -1
  end
  else if
    pos + 2 < n && s.[pos] = '$' && s.[pos + 1] <> '$'
    && s.[pos + 1] <> ' ' && not (escaped s pos)
  then begin
    let rec close i =
      if i >= n then -1
      else if
        s.[i] = '$' && not (escaped s i)
        && (i + 1 >= n || s.[i + 1] <> '$')
        && (i = pos + 1 || s.[i - 1] <> '$')
      then i
      else close (i + 1)
    in
    let close = close (pos + 1) in
    if close > pos + 1 && s.[close - 1] <> ' ' then close else -1
  end
  else -1

type removals = {
  remove_emphasis : bool;
  remove_page_refs : bool;
  remove_tags : bool;
}

let no_removals =
  { remove_emphasis = false; remove_page_refs = false; remove_tags = false }

let removals_of_list options =
  { remove_emphasis = List.mem "emphasis" options
  ; remove_page_refs = List.mem "page-ref" options
  ; remove_tags = List.mem "tag" options }

let space_char c = List.mem c [ ' '; '\t'; '\n'; '\r' ]

let tag_char c =
  (not (space_char c))
  && not (List.mem c [ '#'; '['; ']'; '('; ')'; ','; '.'; ';'; ':'; '\''; '\"'; '`' ])

(* cljs remove-emphasis/page-ref/tags walk the parsed inline AST. The
   line-based exporter has no mldoc AST, so apply the same removals with
   a small scanner before parsing items. Code spans, math fragments and
   page-ref bodies are atomic there just as they are in the AST. *)
let transform_inline removals s =
  if removals = no_removals then s
  else begin
    let n = String.length s in
    let has sub i =
      i + String.length sub <= n
      && String.sub s i (String.length sub) = sub
    in
    let close_tables = Hashtbl.create 8 in
    let close_table token =
      match Hashtbl.find_opt close_tables token with
      | Some table -> table
      | None ->
          let len = String.length token in
          let table = Array.make (n + 1) (-1) in
          let last = ref (-1) in
          for i = n - 1 downto 0 do
            if
              i + len <= n
              && String.sub s i len = token
              && not (escaped s i)
              && (len > 1 || token = "]" || token = ")"
                  || ((i + 1 >= n || s.[i + 1] <> token.[0])
                      && (i = 0 || s.[i - 1] <> token.[0])))
            then last := i;
            table.(i) <- !last
          done;
          Hashtbl.add close_tables token table;
          table
    in
    let find_close token start =
      if start > n then -1 else (close_table token).(start)
    in
    let close_matches token i =
      let len = String.length token in
      i + len <= n
      && String.sub s i len = token
      && not (escaped s i)
      && (len > 1 || token = "]" || token = ")"
          || ((i + 1 >= n || s.[i + 1] <> token.[0])
              && (i = 0 || s.[i - 1] <> token.[0])))
    in
    let find_emphasis_close token start =
      let len = String.length token in
      let rec scan j =
        if j + len > n then -1
        else if s.[j] = '`' && not (escaped s j) then begin
          let rec run_len k = if k < n && s.[k] = '`' then run_len (k + 1) else k - j in
          let run = run_len j in
          let marker = String.make run '`' in
          let code_close = find_close marker (j + run) in
          if code_close >= j + run then scan (code_close + run)
          else scan (j + run)
        end
        else if close_matches token j then j
        else scan (j + 1)
      in
      scan start
    in
    let backtick_run i =
      let rec len j = if j < n && s.[j] = '`' then len (j + 1) else j - i in
      len i
    in
    let rec emit_range start stop =
      let b = Buffer.create (stop - start) in
      let markdown_link_end i =
        let label_start =
          if s.[i] = '!' && i + 1 < stop && s.[i + 1] = '[' then i + 2
          else if s.[i] = '[' && not (has "[[" i) then i + 1
          else -1
        in
        if label_start < 0 then -1
        else
          let label_close = find_close "]" label_start in
          if
            label_close >= label_start
            && label_close + 1 < stop
            && s.[label_close + 1] = '('
          then
            let url_close = find_close ")" (label_close + 2) in
            if url_close >= label_close + 2 && url_close < stop then url_close + 1
            else -1
          else -1
      in
      let rec emit i =
        if i < stop then begin
          if s.[i] = '`' && not (escaped s i) then begin
            let run = backtick_run i in
            let token = String.make run '`' in
            let close = find_close token (i + run) in
            if close >= 0 && close + run <= stop then begin
              Buffer.add_substring b s i (close + run - i);
              emit (close + run)
            end
            else begin
              Buffer.add_substring b s i run;
              emit (i + run)
            end
          end
          else if inline_math_close s i >= 0 then begin
            let close = inline_math_close s i in
            if close < stop then begin
              Buffer.add_substring b s i (close + 1 - i);
              emit (close + 1)
            end
            else begin
              Buffer.add_char b s.[i];
              emit (i + 1)
            end
          end
          else if
            (s.[i] = '[' || s.[i] = '!')
            && not (escaped s i)
            && markdown_link_end i >= 0
          then begin
            let close = markdown_link_end i in
            Buffer.add_substring b s i (close - i);
            emit close
          end
          else if has "[[" i && not (escaped s i) then begin
            let close = find_close "]]" (i + 2) in
            if close > i + 2 && close + 2 <= stop then begin
              if removals.remove_page_refs then
                Buffer.add_substring b s (i + 2) (close - i - 2)
              else
                Buffer.add_substring b s i (close + 2 - i);
              emit (close + 2)
            end
            else begin
              Buffer.add_char b s.[i];
              emit (i + 1)
            end
          end
          else if
            s.[i] = '#' && i + 1 < stop && tag_char s.[i + 1]
            && (i = 0 || space_char s.[i - 1])
          then begin
            let rec tag_end j =
              if j < stop && tag_char s.[j] then tag_end (j + 1) else j
            in
            let close = tag_end (i + 1) in
            if not removals.remove_tags then
              Buffer.add_substring b s i (close - i);
            emit close
          end
          else if removals.remove_emphasis && not (escaped s i) then begin
            let delimiter =
              if has "**" i then Some "**"
              else if has "__" i then Some "__"
              else if has "~~" i then Some "~~"
              else if has "^^" i then Some "^^"
              else if has "==" i then Some "=="
              else if s.[i] = '*' && not (has "**" i) then Some "*"
              else if s.[i] = '_' && not (has "__" i) then Some "_"
              else None
            in
            match delimiter with
            | Some token ->
                let close = find_emphasis_close token (i + String.length token) in
                if close > i + String.length token && close + String.length token <= stop then begin
                  Buffer.add_string b
                    (emit_range (i + String.length token) close);
                  emit (close + String.length token)
                end
                else begin
                  Buffer.add_char b s.[i];
                  emit (i + 1)
                end
            | None ->
                Buffer.add_char b s.[i];
                emit (i + 1)
          end
          else begin
            Buffer.add_char b s.[i];
            emit (i + 1)
          end
        end
      in
      emit start;
      Buffer.contents b
    in
    emit_range 0 n
  end

let transform_content removals content =
  if removals = no_removals then content
  else
    let fence_state = ref None in
    String.split_on_char '
' content
    |> List.map (fun line ->
           let next_state, in_fence = advance_fence_state !fence_state line in
           fence_state := next_state;
           if in_fence then line
           else transform_inline removals line)
    |> String.concat "\n"

let rtrim line =
  let len = String.length line in
  let rec last i =
    if i >= 0 && (line.[i] = ' ' || line.[i] = '\t' || line.[i] = '\r') then
      last (i - 1)
    else i
  in
  let stop = last (len - 1) in
  String.sub line 0 (stop + 1)

let find_char_from s ch start =
  let n = String.length s in
  let rec go i =
    if i >= n then -1
    else if s.[i] = ch then i
    else go (i + 1)
  in
  go start

let known_html_tags =
  String.split_on_char '|'
    "a|abbr|address|area|article|aside|audio|b|base|bdi|bdo|blockquote|body|br|button|canvas|caption|cite|code|col|colgroup|data|datalist|dd|del|dfn|div|dl|dt|em|embed|fieldset|figcaption|figure|footer|form|h1|h2|h3|h4|h5|h6|head|header|hr|html|i|iframe|img|input|ins|kbd|keygen|label|legend|li|link|main|map|mark|meta|meter|nav|noscript|object|ol|optgroup|option|output|p|param|pre|progress|q|rb|rp|rt|rtc|ruby|s|samp|script|section|select|small|source|span|strong|style|sub|sup|table|tbody|td|template|textarea|tfoot|th|thead|time|title|tr|track|u|ul|var|video|details|summary|wbr"

let raw_html_pair_at s i =
  let n = String.length s in
  if
    i + 2 < n && s.[i] = '<'
    && ((s.[i + 1] >= 'a' && s.[i + 1] <= 'z')
        || (s.[i + 1] >= 'A' && s.[i + 1] <= 'Z'))
  then begin
    let rec tag_end j =
      if j < n && s.[j] <> ' ' && s.[j] <> '\t' && s.[j] <> '>' then
        tag_end (j + 1)
      else j
    in
    let stop = tag_end (i + 1) in
    let tag = String.sub s (i + 1) (stop - i - 1) in
    if List.mem (String.lowercase_ascii tag) known_html_tags then begin
      let open_close = find_char_from s '>' stop in
      if
        open_close >= stop
        && s.[open_close - 1] <> '/'
      then begin
        let close_tag = "</" ^ String.lowercase_ascii tag ^ ">" in
        let lower = String.lowercase_ascii s in
        let close_len = String.length close_tag in
        let matches_close j =
          let rec scan k =
            k = close_len
            || (lower.[j + k] = close_tag.[k] && scan (k + 1))
          in
          scan 0
        in
        let lower_tag = String.lowercase_ascii tag in
        let open_prefix = "<" ^ lower_tag in
        let open_len = String.length open_prefix in
        let matches_open j =
          j + open_len <= n
          &&
          let rec scan_prefix k =
            k = open_len
            || (lower.[j + k] = open_prefix.[k] && scan_prefix (k + 1))
          in
          scan_prefix 0
          &&
          (j + open_len < n
           &&
           match lower.[j + open_len] with
           | '>' | ' ' | '\t' | '\r' | '\n' -> true
           | _ -> false)
        in
        let rec scan_nested j depth =
          if j >= n then -1
          else if j + close_len <= n && matches_close j then
            if depth = 1 then j else scan_nested (j + 1) (depth - 1)
          else if matches_open j then begin
            let open_end = find_char_from lower '>' (j + open_len) in
            if open_end < 0 then -1
            else if lower.[open_end - 1] = '/' then
              scan_nested (open_end + 1) depth
            else scan_nested (open_end + 1) (depth + 1)
          end
          else scan_nested (j + 1) depth
        in
        let close_start = scan_nested (open_close + 1) 1 in
        if close_start >= 0 then Some (close_start + close_len) else None
      end
      else None
    end
    else None
  end
  else None

type html_line_segment =
  | Html_text_segment of string list
  | Html_fence_segment of string option * string list
  | Html_quote_segment of string list
  | Html_table_segment of string list
  | Html_raw_html_segment
  | Html_hr_segment
  | Html_latex_segment of string list

let fence_open line =
  let line = Str_util.trim line in
  let len = String.length line in
  if len >= 3 && (String.sub line 0 3 = "```" || String.sub line 0 3 = "~~~")
  then begin
    let info = Str_util.trim (String.sub line 3 (len - 3)) in
    let language =
      match String.split_on_char ' ' info |> List.filter (fun part -> part <> "") with
      | first :: _ -> Some first
      | [] -> None
    in
    Some (line.[0], language)
  end
  else None

let fence_close marker line =
  let line = Str_util.trim line in
  let len = String.length line in
  len >= 3
  &&
  let rec scan i = i = len || (line.[i] = marker && scan (i + 1)) in
  scan 0

let lowercase_trim line = String.lowercase_ascii (Str_util.trim line)

let quote_begin line = lowercase_trim line = "#+begin_quote"
let quote_end line = lowercase_trim line = "#+end_quote"

let latex_begin line =
  let line = Str_util.trim line in
  String.length line >= 6 && String.sub line 0 6 = "\\begin"

let latex_end line =
  let line = Str_util.trim line in
  String.length line >= 4 && String.sub line 0 4 = "\\end"

let single_line_latex line =
  let line = Str_util.trim line in
  if latex_begin line then begin
    let open_brace = String.index_opt line '{' in
    match open_brace with
    | Some open_brace -> (
        let close_brace = String.index_from_opt line open_brace '}' in
        match close_brace with
        | Some close_brace when close_brace > open_brace ->
            let name =
              String.sub line (open_brace + 1) (close_brace - open_brace - 1)
            in
            let end_marker = "\\end{" ^ name ^ "}" in
            let body_start = close_brace + 1 in
            let end_len = String.length end_marker in
            let matches_end pos =
              let rec scan k =
                k = end_len
                || (line.[pos + k] = end_marker.[k] && scan (k + 1))
              in
              scan 0
            in
            let rec find_end pos =
              if pos + end_len > String.length line then -1
              else if matches_end pos then pos
              else find_end (pos + 1)
            in
            let end_pos = find_end body_start in
            if end_pos > body_start then begin
              let opening = String.sub line 0 body_start in
              let body = String.sub line body_start (end_pos - body_start) in
              let trailing_start = end_pos + end_len in
              let trailing =
                if trailing_start < String.length line then
                  Str_util.trim
                    (String.sub line trailing_start
                       (String.length line - trailing_start))
                else ""
              in
              Some ([ opening; body; end_marker ], trailing)
            end
            else None
        | _ -> None)
    | None -> None
  end
  else None

let table_separator_line line =
  let line = Str_util.trim line in
  let len = String.length line in
  let rec scan i seen_dash =
    if i = len then seen_dash
    else
      match line.[i] with
      | '-' -> scan (i + 1) true
      | ':' | ' ' | '|' -> scan (i + 1) seen_dash
      | _ -> false
  in
  len >= 2 && line.[0] = '|' && scan 1 false

let table_row line =
  let line = Str_util.trim line in
  let len = String.length line in
  let rec has_second_pipe i =
    i < len && (line.[i] = '|' || has_second_pipe (i + 1))
  in
  len >= 2 && line.[0] = '|' && (has_second_pipe 1 || table_separator_line line)

let markdown_quote_line line =
  let len = String.length line in
  let start = blank_prefix_length line in
  if start < len && line.[start] = '>' then begin
    let content_start = start + 1 in
    let content_start =
      if content_start < len && line.[content_start] = ' ' then content_start + 1
      else content_start
    in
    Some (String.sub line content_start (len - content_start))
  end
  else None

let raw_html_block_suffix line =
  let start = blank_prefix_length line in
  match raw_html_pair_at line start with
  | Some html_end when html_end > start ->
      Some (String.sub line html_end (String.length line - html_end))
  | _ -> None

let horizontal_rule line =
  match Str_util.trim line with
  | "---" | "***" | "___" -> true
  | _ -> false

let strip_outline_prefix line =
  if String.length line >= 2 && String.sub line 0 2 = "  " then
    String.sub line 2 (String.length line - 2)
  else line

let embedded_heading_text line =
  let stripped = strip_outline_prefix line in
  let text = strip_heading_marker stripped in
  if text <> stripped then Some text else None

let split_html_line_segments lines =
  let rec collect_content marker acc lines =
    match lines with
    | [] -> None
    | line :: rest ->
        if fence_close marker line then Some (List.rev acc, rest)
        else
          (* Blank continuation lines are normalized to an empty string by
             the outline parser; inside a fence they still carry the
             two-space list continuation indent. *)
          let line = if line = "" then "  " else line in
          collect_content marker (line :: acc) rest
  in
  let rec collect_until stop acc lines =
    match lines with
    | [] -> None
    | line :: rest ->
        if stop line then Some (List.rev acc, rest)
        else collect_until stop (line :: acc) rest
  in
  let flush_text text segments =
    match text with
    | [] -> segments
    | text -> Html_text_segment (List.rev text) :: segments
  in
  let starts_nonquote_block line =
    fence_open line <> None
    || quote_begin line
    || latex_begin line
    || raw_html_block_suffix line <> None
    || table_row line
    || horizontal_rule line
    || embedded_heading_text line <> None
  in
  let rec scan text segments lines =
    match lines with
    | [] -> List.rev (flush_text text segments)
    | line :: rest -> (
        match fence_open line with
        | Some (marker, language) -> (
            match collect_content marker [] rest with
            | Some (content, after_close) ->
                let segments = flush_text text segments in
                scan []
                  (Html_fence_segment (language, content) :: segments)
                  after_close
            | None -> scan (line :: text) segments rest)
        | None ->
            if quote_begin line then
              match collect_until quote_end [] rest with
              | Some (content, after_close) ->
                  let segments = flush_text text segments in
                  scan [] (Html_quote_segment content :: segments) after_close
              | None -> scan (line :: text) segments rest
            else if latex_begin line then begin
              match single_line_latex line with
              | Some (latex_lines, trailing) ->
                  let segments = flush_text text segments in
                  let rest =
                    if trailing = "" then rest else ("  " ^ trailing) :: rest
                  in
                  scan [] (Html_latex_segment latex_lines :: segments) rest
              | None ->
              let rec collect_latex acc lines =
                match lines with
                | [] -> None
                | latex_line :: latex_rest ->
                    if latex_end latex_line then
                      Some (List.rev (latex_line :: acc), latex_rest)
                    else collect_latex (latex_line :: acc) latex_rest
              in
              match collect_latex [ line ] rest with
              | Some (latex_lines, after_close) ->
                  let segments = flush_text text segments in
                  scan [] (Html_latex_segment latex_lines :: segments) after_close
              | None -> scan (line :: text) segments rest
            end
            else begin
              match raw_html_block_suffix line with
              | Some suffix ->
                  let rest =
                    if Str_util.trim suffix = "" then rest else suffix :: rest
                  in
                  let segments = flush_text text segments in
                  scan [] (Html_raw_html_segment :: segments) rest
              | None -> (
                  match markdown_quote_line line with
                  | Some first ->
                      let rec take_quote acc lines =
                        match lines with
                        | quote_line :: quote_rest -> (
                            match markdown_quote_line quote_line with
                            | Some content -> take_quote (content :: acc) quote_rest
                            | None ->
                                if
                                  Str_util.trim quote_line = ""
                                  || starts_nonquote_block quote_line
                                then (List.rev acc, lines)
                                else
                                  take_quote
                                    (strip_outline_prefix quote_line :: acc)
                                    quote_rest)
                        | [] -> (List.rev acc, [])
                      in
                      let quote_lines, after_quote = take_quote [ first ] rest in
                      let segments = flush_text text segments in
                      scan [] (Html_quote_segment quote_lines :: segments) after_quote
                  | None ->
                      if table_row line then begin
                        let rec take_rows acc lines =
                          match lines with
                          | row :: rows when table_row row -> take_rows (row :: acc) rows
                          | _ -> (List.rev acc, lines)
                        in
                        let rows, after_rows = take_rows [] lines in
                        let segments = flush_text text segments in
                        scan [] (Html_table_segment rows :: segments) after_rows
                      end
                      else if horizontal_rule line then begin
                        let segments = flush_text text segments in
                        scan [] (Html_hr_segment :: segments) rest
                      end
                      else begin
                        let line =
                          match embedded_heading_text line with
                          | Some heading -> heading
                          | None -> line
                        in
                        scan (line :: text) segments rest
                      end)
            end)
  in
  scan [] [] lines


let normalize_macro_arguments arguments =
  if String.contains arguments ',' then begin
    let len = String.length arguments in
    let pieces = ref [] in
    let start = ref 0 in
    let bracket_depth = ref 0 in
    let in_quote = ref false in
    let i = ref 0 in
    while !i < len do
      let c = arguments.[!i] in
      if c = '"' && not (escaped arguments !i) then in_quote := not !in_quote
      else if not !in_quote then begin
        if c = '[' && !i + 1 < len && arguments.[!i + 1] = '[' then begin
          incr bracket_depth;
          incr i
        end
        else if
          c = ']' && !i + 1 < len && arguments.[!i + 1] = ']'
          && !bracket_depth > 0
        then begin
          decr bracket_depth;
          incr i
        end
        else if c = ',' && !bracket_depth = 0 then begin
          pieces := String.sub arguments !start (!i - !start) :: !pieces;
          start := !i + 1
        end
      end;
      incr i
    done;
    pieces := String.sub arguments !start (len - !start) :: !pieces;
    !pieces |> List.rev |> List.map Str_util.trim |> String.concat ","
  end
  else arguments


let normalized_macro_text inner =
  let inner = Str_util.trim inner in
  let len = String.length inner in
  let rec name_end j =
    if j < len && inner.[j] <> ' ' && inner.[j] <> '\t' && inner.[j] <> '(' then
      name_end (j + 1)
    else j
  in
  let end_pos = name_end 0 in
  let name = String.sub inner 0 end_pos in
  let arguments =
    normalize_macro_arguments
      (Str_util.trim (String.sub inner end_pos (len - end_pos)))
  in
  if name = "cloze" then arguments
  else if arguments = "" then "{{" ^ name ^ "}}"
  else "{{" ^ name ^ "(" ^ arguments ^ ")}}"


let split_words s =
  String.split_on_char ' ' s |> List.filter (fun part -> part <> "")

let digit_string s =
  s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s

let parse_date_token token =
  match String.split_on_char '-' token with
  | [ year; month; day ]
    when digit_string year && digit_string month && digit_string day ->
      Some (int_of_string year, int_of_string month, int_of_string day)
  | _ -> None

let parse_time_token token =
  try
    Scanf.sscanf token "%d:%d" (fun hour minute -> Some (hour, minute))
  with _ -> None

let parse_repetition_token token =
  let len = String.length token in
  if len < 2 || (token.[0] <> '+' && token.[0] <> '.') then None
  else begin
    let kind, start =
      if token.[1] <> '+' then ("+", 1)
      else if token.[0] = '+' then ("++", 2)
      else (".", 2)
    in
    if start >= len || not (digit_string (String.make 1 token.[start])) then
      None
    else begin
      let rec digits_stop j =
        if j < len && token.[j] >= '0' && token.[j] <= '9' then
          digits_stop (j + 1)
        else j
      in
      let stop = digits_stop start in
      if stop < len then
        match int_of_string_opt (String.sub token start (stop - start)) with
        | Some n ->
            let duration = token.[stop] in
            if List.mem duration [ 'h'; 'd'; 'w'; 'm'; 'y' ] then
              Some (Printf.sprintf "%s%d%c" kind n duration)
            else None
        | None -> None
      else None
    end
  end

let normalize_timestamp_body body =
  match split_words body with
  | date_token :: wday :: rest
    when String.for_all
           (fun c ->
             (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))
           wday -> (
      match parse_date_token date_token with
      | Some (year, month, day) -> (
          match rest with
          | _ :: _ :: _ :: _ -> None
          | _ ->
              let time, repetition =
                match rest with
                | [] -> (None, None)
                | [ token ] ->
                    if token <> "" && (token.[0] = '+' || token.[0] = '.') then
                      (None, parse_repetition_token token)
                    else (parse_time_token token, None)
                | [ time_token; repetition_token ] ->
                    (parse_time_token time_token, parse_repetition_token repetition_token)
                | _ -> (None, None)
              in
              let time =
                match time with
                | Some (hour, minute) -> Printf.sprintf " %02d:%02d" hour minute
                | None -> ""
              in
              let repetition =
                match repetition with
                | Some repetition -> " " ^ repetition
                | None -> ""
              in
              Some
                (Printf.sprintf "%d-%02d-%02d %s%s%s" year month day wday
                   time repetition))
      | None -> None)
  | _ -> None

let rec timestamp_at s i =
  let n = String.length s in
  if i < n && (s.[i] = '<' || s.[i] = '[') then begin
    let close_char = if s.[i] = '<' then '>' else ']' in
    let close = find_char_from s close_char (i + 1) in
    if close > i + 1 then
      let body = String.sub s (i + 1) (close - i - 1) in
      match normalize_timestamp_body body with
      | Some normalized
        when not
               (s.[i] = '[' && close + 1 < n && s.[close + 1] = '('
                && find_char_from s ')' (close + 2) >= 0) ->
          let rendered =
            (if s.[i] = '<' then "<" ^ normalized ^ ">"
             else "[" ^ normalized ^ "]")
          in
          let close_next = close + 1 in
          if
            close_next + 2 < n
            && String.sub s close_next 2 = "--"
            && (s.[close_next + 2] = '<' || s.[close_next + 2] = '[')
          then
            match timestamp_at s (close_next + 2) with
            | Some (stop_text, stop_end) ->
                Some (rendered ^ "--" ^ stop_text, stop_end)
            | None -> Some (rendered, close_next)
          else Some (rendered, close_next)
      | Some _ -> None
      | None -> None
    else None
  end
  else None

let prefixed_timestamp_at s i =
  let prefixes = [ "SCHEDULED: "; "DEADLINE: "; "CLOSED: "; "CLOCK: " ] in
  let rec choose = function
    | [] -> None
    | prefix :: rest ->
        let len = String.length prefix in
        if
          i + len <= String.length s
          && String.sub s i len = prefix
        then
          match timestamp_at s (i + len) with
          | Some (timestamp, stop) -> Some (prefix ^ timestamp, stop)
          | None -> choose rest
        else choose rest
  in
  choose prefixes

let cookie_at s i =
  let n = String.length s in
  if i < n && s.[i] = '[' then begin
    let digit c = c >= '0' && c <= '9' in
    let rec digits j =
      if j < n && digit s.[j] then digits (j + 1) else j
    in
    let first_end = digits (i + 1) in
    if first_end > i + 1 && first_end < n then begin
      let linked_label stop =
        stop < n && s.[stop] = '('
        && (match String.index_from_opt s (stop + 1) ')' with
            | Some _ -> true
            | None -> false)
      in
      if s.[first_end] = '%' && first_end + 1 < n && s.[first_end + 1] = ']'
      then
        let stop = first_end + 2 in
        if linked_label stop then None else Some stop
      else if s.[first_end] = '/' then begin
        let second_end = digits (first_end + 1) in
        if
          second_end > first_end + 1 && second_end < n
          && s.[second_end] = ']'
        then
          let stop = second_end + 1 in
          if linked_label stop then None else Some stop
        else None
      end
      else None
    end
    else None
  end
  else None

let angle_quick_link inner =
  let len = String.length inner in
  let colon = String.index_opt inner ':' in
  match colon with
  | None -> None
  | Some colon ->
      let is_scheme_first c =
        (c >= 'a' && c <= 'z')
        || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9')
      in
      let is_scheme_char c = is_scheme_first c || List.mem c [ '+'; '-'; '.' ] in
      let valid_scheme =
        colon > 0 && is_scheme_first inner.[0]
        &&
        let rec scan j =
          if j = colon then true
          else is_scheme_char inner.[j] && scan (j + 1)
        in
        scan 1
      in
      if not valid_scheme then None
      else begin
        let protocol = String.sub inner 0 colon in
        let after = String.sub inner (colon + 1) (len - colon - 1) in
        let link =
          if String.length after >= 2 && String.sub after 0 2 = "//" then
            String.sub after 2 (String.length after - 2)
          else after
        in
        let valid_link =
          link <> ""
          && String.for_all
               (fun c -> not (List.mem c [ ' '; '\t'; '\r'; '\n'; '>' ]))
               link
        in
        if valid_link then Some (protocol, link) else None
      end

let angle_email inner =
  let at = String.index_opt inner '@' in
  match at with
  | Some at when at > 0 && at + 1 < String.length inner ->
      let valid_part part extra =
        part <> ""
        && String.for_all
             (fun c ->
               not
                 (List.mem c
                    ([ '<'; '>'; '@'; ','; ' '; '\r'; '\n'; '\t' ] @ extra)))
             part
      in
      let local_part = String.sub inner 0 at in
      let domain =
        String.sub inner (at + 1) (String.length inner - at - 1)
      in
      if valid_part local_part [] && valid_part domain [ '\''; '\"' ] then
        Some inner
      else None
  | _ -> None

let entity_unicode_table =
  let table = Hashtbl.create 512 in
  List.iter
    (fun (name, unicode) -> Hashtbl.add table name unicode)
    [
      ( "Agrave", "À" );
      ( "agrave", "à" );
      ( "Aacute", "Á" );
      ( "aacute", "á" );
      ( "Acirc", "Â" );
      ( "acirc", "â" );
      ( "Atilde", "Ã" );
      ( "atilde", "ã" );
      ( "Auml", "Ä" );
      ( "auml", "ä" );
      ( "Aring", "Å" );
      ( "AA", "Å" );
      ( "aring", "å" );
      ( "AElig", "Æ" );
      ( "aelig", "æ" );
      ( "Ccedil", "Ç" );
      ( "ccedil", "ç" );
      ( "Egrave", "È" );
      ( "egrave", "è" );
      ( "Eacute", "É" );
      ( "eacute", "é" );
      ( "Ecirc", "Ê" );
      ( "ecirc", "ê" );
      ( "Euml", "Ë" );
      ( "euml", "ë" );
      ( "Igrave", "Ì" );
      ( "igrave", "ì" );
      ( "Iacute", "Í" );
      ( "iacute", "í" );
      ( "Icirc", "Î" );
      ( "icirc", "î" );
      ( "Iuml", "Ï" );
      ( "iuml", "ï" );
      ( "Ntilde", "Ñ" );
      ( "ntilde", "ñ" );
      ( "Ograve", "Ò" );
      ( "ograve", "ò" );
      ( "Oacute", "Ó" );
      ( "oacute", "ó" );
      ( "Ocirc", "Ô" );
      ( "ocirc", "ô" );
      ( "Otilde", "Õ" );
      ( "otilde", "õ" );
      ( "Ouml", "Ö" );
      ( "ouml", "ö" );
      ( "Oslash", "Ø" );
      ( "oslash", "ø" );
      ( "OElig", "Œ" );
      ( "oelig", "œ" );
      ( "Scaron", "Š" );
      ( "scaron", "š" );
      ( "szlig", "ß" );
      ( "Ugrave", "Ù" );
      ( "ugrave", "ù" );
      ( "Uacute", "Ú" );
      ( "uacute", "ú" );
      ( "Ucirc", "Û" );
      ( "ucirc", "û" );
      ( "Uuml", "Ü" );
      ( "uuml", "ü" );
      ( "Yacute", "Ý" );
      ( "yacute", "ý" );
      ( "Yuml", "Ÿ" );
      ( "yuml", "ÿ" );
      ( "fnof", "ƒ" );
      ( "real", "ℜ" );
      ( "image", "ℑ" );
      ( "weierp", "℘" );
      ( "Alpha", "Α" );
      ( "alpha", "α" );
      ( "Beta", "Β" );
      ( "beta", "β" );
      ( "Gamma", "Γ" );
      ( "gamma", "γ" );
      ( "Delta", "Δ" );
      ( "delta", "δ" );
      ( "Epsilon", "Ε" );
      ( "epsilon", "ε" );
      ( "varepsilon", "ε" );
      ( "Zeta", "Ζ" );
      ( "zeta", "ζ" );
      ( "Eta", "Η" );
      ( "eta", "η" );
      ( "Theta", "Θ" );
      ( "theta", "θ" );
      ( "thetasym", "ϑ" );
      ( "vartheta", "ϑ" );
      ( "Iota", "Ι" );
      ( "iota", "ι" );
      ( "Kappa", "Κ" );
      ( "kappa", "κ" );
      ( "Lambda", "Λ" );
      ( "lambda", "λ" );
      ( "Mu", "Μ" );
      ( "mu", "μ" );
      ( "nu", "ν" );
      ( "Nu", "Ν" );
      ( "Xi", "Ξ" );
      ( "xi", "ξ" );
      ( "Omicron", "Ο" );
      ( "omicron", "ο" );
      ( "Pi", "Π" );
      ( "pi", "π" );
      ( "Rho", "Ρ" );
      ( "rho", "ρ" );
      ( "Sigma", "Σ" );
      ( "sigma", "σ" );
      ( "sigmaf", "ς" );
      ( "varsigma", "ς" );
      ( "Tau", "Τ" );
      ( "Upsilon", "Υ" );
      ( "upsih", "ϒ" );
      ( "upsilon", "υ" );
      ( "Phi", "Φ" );
      ( "phi", "φ" );
      ( "Chi", "Χ" );
      ( "chi", "χ" );
      ( "acutex", "𝑥́" );
      ( "Psi", "Ψ" );
      ( "psi", "ψ" );
      ( "tau", "τ" );
      ( "Omega", "Ω" );
      ( "omega", "ω" );
      ( "piv", "ϖ" );
      ( "partial", "∂" );
      ( "alefsym", "ℵ" );
      ( "ETH", "Ð" );
      ( "eth", "ð" );
      ( "THORN", "Þ" );
      ( "thorn", "þ" );
      ( "dots", "…" );
      ( "hellip", "…" );
      ( "middot", "·" );
      ( "iexcl", "¡" );
      ( "iquest", "¿" );
      ( "shy", "" );
      ( "ndash", "–" );
      ( "mdash", "—" );
      ( "quot", "\"" );
      ( "acute", "´" );
      ( "ldquo", "“" );
      ( "rdquo", "”" );
      ( "bdquo", "„" );
      ( "lsquo", "‘" );
      ( "rsquo", "’" );
      ( "sbquo", "‚" );
      ( "laquo", "«" );
      ( "raquo", "»" );
      ( "lsaquo", "‹" );
      ( "rsaquo", "›" );
      ( "circ", "ˆ" );
      ( "vert", "|" );
      ( "brvbar", "¦" );
      ( "sect", "§" );
      ( "amp", "&" );
      ( "lt", "<" );
      ( "gt", ">" );
      ( "tilde", "~" );
      ( "dagger", "†" );
      ( "Dagger", "‡" );
      ( "nbsp", " " );
      ( "ensp", " " );
      ( "emsp", " " );
      ( "thinsp", " " );
      ( "curren", "¤" );
      ( "cent", "¢" );
      ( "pound", "£" );
      ( "yen", "¥" );
      ( "euro", "€" );
      ( "EUR", "€" );
      ( "EURdig", "€" );
      ( "EURhv", "€" );
      ( "EURcr", "€" );
      ( "EURtm", "€" );
      ( "copy", "©" );
      ( "reg", "®" );
      ( "trade", "™" );
      ( "minus", "−" );
      ( "pm", "±" );
      ( "plusmn", "±" );
      ( "times", "×" );
      ( "frasl", "⁄" );
      ( "div", "÷" );
      ( "frac12", "½" );
      ( "frac14", "¼" );
      ( "frac34", "¾" );
      ( "permil", "‰" );
      ( "sup1", "¹" );
      ( "sup2", "²" );
      ( "sup3", "³" );
      ( "radic", "√" );
      ( "sum", "∑" );
      ( "prod", "∏" );
      ( "micro", "µ" );
      ( "macr", "¯" );
      ( "deg", "°" );
      ( "prime", "′" );
      ( "Prime", "″" );
      ( "infin", "∞" );
      ( "infty", "∞" );
      ( "prop", "∝" );
      ( "proptp", "∝" );
      ( "not", "¬" );
      ( "land", "∧" );
      ( "wedge", "∧" );
      ( "lor", "∨" );
      ( "vee", "∨" );
      ( "cap", "∩" );
      ( "cup", "∪" );
      ( "int", "∫" );
      ( "there4", "∴" );
      ( "sim", "∼" );
      ( "cong", "≅" );
      ( "simeq", "≅" );
      ( "asymp", "≈" );
      ( "approx", "≈" );
      ( "ne", "≠" );
      ( "neq", "≠" );
      ( "equiv", "≡" );
      ( "le", "≤" );
      ( "ge", "≥" );
      ( "sub", "⊂" );
      ( "subset", "⊂" );
      ( "sup", "⊃" );
      ( "supset", "⊃" );
      ( "nsub", "⊄" );
      ( "sube", "⊆" );
      ( "nsup", "⊅" );
      ( "supe", "⊇" );
      ( "forall", "∀" );
      ( "exist", "∃" );
      ( "exists", "∃" );
      ( "empty", "∅" );
      ( "emptyset", "∅" );
      ( "isin", "∈" );
      ( "in", "∈" );
      ( "notin", "∉" );
      ( "ni", "∋" );
      ( "nabla", "∇" );
      ( "ang", "∠" );
      ( "angle", "∠" );
      ( "perp", "⊥" );
      ( "sdot", "⋅" );
      ( "cdot", "⋅" );
      ( "lceil", "⌈" );
      ( "rceil", "⌉" );
      ( "lfloor", "⌊" );
      ( "rfloor", "⌋" );
      ( "lang", "⟨" );
      ( "rang", "⟩" );
      ( "larr", "←" );
      ( "leftarrow", "←" );
      ( "gets", "←" );
      ( "lArr", "⇐" );
      ( "Leftarrow", "⇐" );
      ( "uarr", "↑" );
      ( "uparrow", "↑" );
      ( "uArr", "⇑" );
      ( "Uparrow", "⇑" );
      ( "rarr", "→" );
      ( "to", "→" );
      ( "rightarrow", "→" );
      ( "rArr", "⇒" );
      ( "Rightarrow", "⇒" );
      ( "darr", "↓" );
      ( "downarrow", "↓" );
      ( "dArr", "⇓" );
      ( "Downarrow", "⇓" );
      ( "harr", "↔" );
      ( "leftrightarrow", "↔" );
      ( "hArr", "⇔" );
      ( "Leftrightarrow", "⇔" );
      ( "crarr", "↵" );
      ( "hookleftarrow", "↵" );
      ( "arccos", "arccos" );
      ( "arcsin", "arcsin" );
      ( "arctan", "arctan" );
      ( "arg", "arg" );
      ( "cos", "cos" );
      ( "cosh", "cosh" );
      ( "cot", "cot" );
      ( "coth", "coth" );
      ( "csc", "csc" );
      ( "deg", "deg" );
      ( "det", "det" );
      ( "dim", "dim" );
      ( "exp", "exp" );
      ( "gcd", "gcd" );
      ( "hom", "hom" );
      ( "inf", "inf" );
      ( "ker", "ker" );
      ( "lg", "lg" );
      ( "lim", "lim" );
      ( "liminf", "liminf" );
      ( "limsup", "limsup" );
      ( "ln", "ln" );
      ( "log", "log" );
      ( "max", "max" );
      ( "min", "min" );
      ( "Pr", "Pr" );
      ( "sec", "sec" );
      ( "sin", "sin" );
      ( "sinh", "sinh" );
      ( "sup", "sup" );
      ( "tan", "tan" );
      ( "tanh", "tanh" );
      ( "bull", "•" );
      ( "bullet", "•" );
      ( "star", "⋆" );
      ( "lowast", "∗" );
      ( "ast", "*" );
      ( "odot", "ʘ" );
      ( "oplus", "⊕" );
      ( "otimes", "⊗" );
      ( "checkmark", "✓" );
      ( "para", "¶" );
      ( "ordf", "ª" );
      ( "ordm", "º" );
      ( "cedil", "¸" );
      ( "oline", "‾" );
      ( "uml", "¨" );
      ( "zwnj", "‌" );
      ( "zwj", "‍" );
      ( "lrm", "‎" );
      ( "rlm", "‏" );
      ( "smile", "⌣" );
      ( "smiley", "☺" );
      ( "blacksmile", "☻" );
      ( "sad", "☹" );
      ( "clubs", "♣" );
      ( "clubsuit", "♣" );
      ( "spades", "♠" );
      ( "spadesuit", "♠" );
      ( "hearts", "♥" );
      ( "heartsuit", "♥" );
      ( "diams", "♦" );
      ( "diamondsuit", "♦" );
      ( "Diamond", "⋄" );
      ( "loz", "◊" );
    ];
  table

let entity_unicode name = Hashtbl.find_opt entity_unicode_table name

(* mldoc serializes inline footnote references as [name] in OPML. *)
let opml_inline s =
  let n = String.length s in
  let b = Buffer.create n in
  let next_close = Array.make n (-1) in
  let last_close = ref (-1) in
  for j = n - 1 downto 0 do
    if s.[j] = ']' then last_close := j;
    next_close.(j) <- !last_close
  done;
  let code_delimiter = ref 0 in
  let backtick_run i =
    let rec len j = if j < n && s.[j] = '`' then len (j + 1) else j - i in
    len i
  in
  let ensure_math_space () =
    if
      Buffer.length b > 0
      && Buffer.nth b (Buffer.length b - 1) <> ' '
    then Buffer.add_char b ' '
  in
  let skip_spaces i =
    let rec scan j = if j < n && s.[j] = ' ' then scan (j + 1) else j in
    scan i
  in
  let emit_math pos =
    let close = inline_math_close s pos in
    ensure_math_space ();
    Buffer.add_substring b s pos (close - pos + 1);
    Buffer.add_char b ' ';
    skip_spaces (close + 1)
  in
  let word_char c =
    (c >= 'a' && c <= 'z')
    || (c >= 'A' && c <= 'Z')
    || (c >= '0' && c <= '9')
    || c = '-'
  in
  let emphasis_at i =
    let try_marker marker replacement =
      let len = String.length marker in
      if
        i + len < n && String.sub s i len = marker
        && (i = 0 || not (word_char s.[i - 1]))
        && not (space_char s.[i + len])
      then begin
        let rec scan j =
          if j + len > n then -1
          else if
            String.sub s j len = marker
            && s.[j - 1] <> ' '
            && (j + len >= n || not (word_char s.[j + len]))
          then j
          else scan (j + 1)
        in
        let close = scan (i + len) in
        if close > i + len then Some (replacement, close + len, i + len, close)
        else None
      end
      else None
    in
    match try_marker "__" "**" with
    | Some result -> Some result
    | None -> try_marker "_" "*"
  in
  let macro_close start =
    let rec scan j =
      if j + 1 >= n then -1
      else if s.[j] = '}' && s.[j + 1] = '}' then j
      else scan (j + 1)
    in
    scan start
  in
  let protected_markup_end i =
    let find_char ch start =
      let rec scan j =
        if j >= n then -1 else if s.[j] = ch then j else scan (j + 1)
      in
      scan start
    in
    if i + 1 < n && s.[i] = '[' && s.[i + 1] = '[' && not (escaped s i) then begin
      let rec scan j =
        if j + 1 >= n then -1
        else if s.[j] = ']' && s.[j + 1] = ']' then j + 2
        else scan (j + 1)
      in
      scan (i + 2)
    end
    else if s.[i] = '[' && not (escaped s i) then begin
      let label_close = find_char ']' (i + 1) in
      if
        label_close > i + 1 && label_close + 1 < n
        && s.[label_close + 1] = '('
      then begin
        let url_close = find_char ')' (label_close + 2) in
        if url_close >= label_close + 2 then url_close + 1 else -1
      end
      else -1
    end
    else -1
  in
  let rec emit i =
    if i < n then begin
      if s.[i] = '`' then begin
        let run = backtick_run i in
        if !code_delimiter = 0 then code_delimiter := run
        else if run = !code_delimiter then code_delimiter := 0;
        Buffer.add_substring b s i run;
        emit (i + run)
      end
      else if !code_delimiter = 0 && inline_math_close s i >= 0 then
        emit (emit_math i)
      else if s.[i] = ' ' then begin
        let next = skip_spaces i in
        if !code_delimiter = 0 && inline_math_close s next >= 0 then
          emit (emit_math next)
        else begin
          Buffer.add_char b s.[i];
          emit (i + 1)
        end
      end
      else if !code_delimiter = 0 && s.[i] = '\\' && i + 1 < n then begin
        let letter c =
          (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        in
        let rec name_end j =
          if j < n && letter s.[j] then name_end (j + 1) else j
        in
        let stop = name_end (i + 1) in
        if stop > i + 1 then begin
          let name = String.sub s (i + 1) (stop - i - 1) in
          let stop =
            if stop + 1 < n && s.[stop] = '{' && s.[stop + 1] = '}' then
              stop + 2
            else stop
          in
          (match entity_unicode name with
           | Some unicode -> Buffer.add_string b unicode
           | None -> Buffer.add_string b name);
          emit stop
        end
        else if
          List.mem s.[i + 1]
            [ '*'; '_'; '`'; '['; ']'; '('; ')'; '#'; '~'; '^'; '+'; '\\'; '{'; '}' ]
        then begin
          Buffer.add_char b s.[i + 1];
          emit (i + 2)
        end
        else begin
          Buffer.add_char b s.[i];
          emit (i + 1)
        end
      end
      else if !code_delimiter = 0 && s.[i] = '<' && not (escaped s i) then begin
        let close = find_char_from s '>' (i + 1) in
        if close > i + 1 then begin
          let inner = String.sub s (i + 1) (close - i - 1) in
          match angle_quick_link inner with
          | Some (protocol, link) ->
              Buffer.add_string b (protocol ^ "://" ^ link);
              emit (close + 1)
          | None -> (
              match timestamp_at s i with
              | Some (timestamp, stop) ->
                  Buffer.add_string b timestamp;
                  emit stop
              | None ->
                  Buffer.add_char b s.[i];
                  emit (i + 1))
        end
        else begin
          Buffer.add_char b s.[i];
          emit (i + 1)
        end
      end
      else if
        !code_delimiter = 0 && i + 1 < n && s.[i] = '{' && s.[i + 1] = '{'
      then begin
        let close = macro_close (i + 2) in
        if close > i + 2 then begin
          Buffer.add_string b
            (normalized_macro_text (String.sub s (i + 2) (close - i - 2)));
          emit (close + 2)
        end
        else begin
          Buffer.add_char b s.[i];
          emit (i + 1)
        end
      end
      else if
        !code_delimiter = 0 && s.[i] = '['
        && protected_markup_end i > i
      then begin
        let stop = protected_markup_end i in
        Buffer.add_substring b s i (stop - i);
        emit stop
      end
      else if
        !code_delimiter = 0 && i + 2 < n
        && String.sub s i 2 = "=="
      then begin
        let rec scan_close j =
          if j + 2 > n then -1
          else if s.[j] = '`' then begin
            let rec run_len k =
              if k < n && s.[k] = '`' then run_len (k + 1) else k - j
            in
            let run = run_len j in
            let rec code_close k =
              if k + run > n then -1
              else if String.sub s k run = String.make run '`' then k
              else code_close (k + 1)
            in
            let close = code_close (j + run) in
            if close >= 0 then scan_close (close + run) else scan_close (j + run)
          end
          else if String.sub s j 2 = "==" then j
          else scan_close (j + 1)
        in
        let close = scan_close (i + 2) in
        if close > i + 2 then begin
          (* mldoc normalizes markdown ==highlight== to Logseq's ^^ form in
             OPML simple text. *)
          Buffer.add_string b "^^";
          Buffer.add_substring b s (i + 2) (close - i - 2);
          Buffer.add_string b "^^";
          emit (close + 2)
        end
        else begin
          Buffer.add_char b s.[i];
          emit (i + 1)
        end
      end
      else if !code_delimiter = 0 && s.[i] = '_' then begin
        match emphasis_at i with
        | Some (replacement, stop, inner_start, inner_stop) ->
            Buffer.add_char b replacement.[0];
            if String.length replacement > 1 then Buffer.add_char b replacement.[1];
            Buffer.add_substring b s inner_start (inner_stop - inner_start);
            Buffer.add_char b replacement.[0];
            if String.length replacement > 1 then Buffer.add_char b replacement.[1];
            emit stop
        | None ->
            Buffer.add_char b s.[i];
            emit (i + 1)
      end
      else if
        !code_delimiter = 0 && s.[i] = '['
        && (match timestamp_at s i with Some _ -> true | None -> false)
      then begin
        match timestamp_at s i with
        | Some (timestamp, stop) ->
            Buffer.add_string b timestamp;
            emit stop
        | None ->
            Buffer.add_char b s.[i];
            emit (i + 1)
      end
      else if
        !code_delimiter = 0
        && i + 2 < n
        && s.[i] = '['
        && s.[i + 1] = '^'
      then begin
        let close = next_close.(i + 2) in
        if close > i + 2 then begin
          Buffer.add_char b '[';
          Buffer.add_substring b s (i + 2) (close - i - 2);
          Buffer.add_char b ']';
          emit (close + 1)
        end
        else begin
          Buffer.add_char b s.[i];
          emit (i + 1)
        end
      end
      else begin
        Buffer.add_char b s.[i];
        emit (i + 1)
      end
    end
  in
  emit 0;
  Buffer.contents b

(* cljs block-paragraph prepends a space and each Break_Line contributes
   another; merge-adjacent-spaces&newlines drops such generated spaces
   next to literal whitespace in the raw text. *)
let opml_paragraph lines =
  let b = Buffer.create 128 in
  let has_output = ref false in
  let ends_space = ref false in
  let pending_space = ref false in
  let add_space () =
    if !has_output && not !ends_space then pending_space := true
  in
  let add_raw s =
    if s <> "" then begin
      if !pending_space && s.[0] <> ' ' then Buffer.add_char b ' ';
      Buffer.add_string b s;
      has_output := true;
      ends_space := s.[String.length s - 1] = ' ';
      pending_space := false
    end
  in
  pending_space := true;
  List.iter
    (fun line ->
      if Str_util.trim line <> "" then begin
        add_raw (opml_inline line);
        add_space ()
      end)
    lines;
  if !pending_space then Buffer.add_char b ' ';
  Buffer.contents b

let opml_content_paragraph lines =
  opml_paragraph (List.map (fun line -> rtrim (strip_outline_prefix line)) lines)

let opml_latex lines =
  lines
  |> List.map (fun line -> rtrim (strip_outline_prefix line))
  |> List.filter (fun line -> line <> "")
  |> String.concat " "

let segment_is_structured = function
  | Html_text_segment _ -> false
  | Html_fence_segment _ | Html_quote_segment _ | Html_table_segment _
  | Html_raw_html_segment | Html_hr_segment | Html_latex_segment _ -> true

let segments_with_head head lines =
  let candidate_segments = split_html_line_segments (head :: lines) in
  match candidate_segments with
  | segment :: _ when segment_is_structured segment -> candidate_segments
  | _ -> split_html_line_segments lines

let opml_structured_paragraph ?head lines =
  let segments =
    match head with
    | Some head -> segments_with_head head lines
    | None -> split_html_line_segments lines
  in
  let structured = List.exists segment_is_structured segments in
  if not structured then opml_paragraph (List.map rtrim lines)
  else begin
    let render_segment = function
      | Html_fence_segment (_, fence_lines) ->
          (* Match OPML's flattened source lines, including the two spaces
             that represent each source-line break. *)
          String.concat " " (List.map (fun line -> line ^ "  ") fence_lines)
      | Html_quote_segment quote_lines -> opml_content_paragraph quote_lines
      | Html_table_segment _ | Html_raw_html_segment | Html_hr_segment -> ""
      | Html_latex_segment latex_lines -> opml_latex latex_lines
      | Html_text_segment text_lines -> opml_content_paragraph text_lines
    in
    (* mldoc still emits line-break whitespace around ignored or closed
       block forms; fenced blocks also preserve their content indentation. *)
    let rec loop pending_spaces acc segments =
      match segments with
      | [] -> String.concat "" (List.rev acc)
      | segment :: rest -> (
          match segment with
          | Html_text_segment text_lines ->
              loop 0
                ((String.make pending_spaces ' '
                  ^ opml_content_paragraph text_lines)
                 :: acc)
                rest
          | Html_quote_segment _ ->
              loop 1 (render_segment segment :: acc) rest
          | Html_fence_segment _ ->
              loop 3 (render_segment segment :: acc) rest
          | Html_table_segment _ | Html_hr_segment ->
              loop 1 (render_segment segment :: acc) rest
          | Html_raw_html_segment ->
              loop pending_spaces (render_segment segment :: acc) rest
          | Html_latex_segment _ ->
              loop 1 (render_segment segment :: acc) rest)
    in
    loop 0 [] segments
  end

let opml_footnote name first lines =
  let lines =
    List.filter
      (fun line -> line <> "")
      (List.map (fun line -> opml_inline line) (first :: lines))
  in
  "[^" ^ name ^ "]: " ^ String.concat " " lines

let opml_parts ?head parts =
  String.concat ""
    (List.mapi
       (fun index part ->
         match part with
         | Paragraph_part lines ->
             let head = if index = 0 then head else None in
             opml_structured_paragraph ?head lines
         | Footnote_part (name, first, lines) -> opml_footnote name first lines)
       parts)

let drop_last_space text =
  let len = String.length text in
  if len > 0 && text.[len - 1] = ' ' then String.sub text 0 (len - 1)
  else text

let head_structured_consumed head parts =
  let lines =
    match parts with
    | Paragraph_part lines :: _ -> Some lines
    | [] -> Some []
    | Footnote_part _ :: _ -> None
  in
  match lines with
  | Some lines -> (
      match split_html_line_segments (head :: lines) with
      | segment :: _ when segment_is_structured segment -> true
      | _ -> false)
  | None -> false

let ends_with_line_break_segment head parts =
  if not (head_structured_consumed head parts) then false
  else begin
    let lines =
      match parts with
      | Paragraph_part lines :: _ -> lines
      | [] | Footnote_part _ :: _ -> []
    in
    match List.rev (split_html_line_segments (head :: lines)) with
    | Html_quote_segment _ :: _ | Html_fence_segment _ :: _ -> true
    | _ -> false
  end

let opml ~title ~indent_unit ?(removals = no_removals) ?(level = None)
    content =
  let roots =
    tree_of_content ~indent_unit
      (transform_content removals (strip_ignored_org_blocks content))
    |> keep_only_level level
  in
  let b = Buffer.create 1024 in
  Buffer.add_string b
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>";
  esc_text b title;
  Buffer.add_string b "</title>\n  </head>\n  <body>\n";
  let rec node depth final_block (n : node) =
    pad b depth;
    Buffer.add_string b "<outline text=\"";
    let head_text =
      if head_structured_consumed n.text n.parts then "" else opml_inline n.text
    in
    let parts =
      match n.parts with
      | [] when head_structured_consumed n.text n.parts -> [ Paragraph_part [] ]
      | parts -> parts
    in
    let parts_text = opml_parts ~head:n.text parts in
    let text = head_text ^ parts_text in
    let literal_head_trailing_space =
      n.parts = []
      && String.length n.text > 0
      && n.text.[String.length n.text - 1] = ' '
    in
    let preserve_trailing_space =
      literal_head_trailing_space || ends_with_line_break_segment n.text n.parts
    in
    let text =
      if final_block && n.kids = [] && not preserve_trailing_space then
        drop_last_space text
      else text
    in
    esc_attr b text;
    match n.kids with
    | [] -> Buffer.add_string b "\"/>\n"
    | kids ->
        Buffer.add_string b "\">\n";
        let last_index = List.length kids - 1 in
        List.iteri
          (fun index kid -> node (depth + 1) (final_block && index = last_index) kid)
          kids;
        pad b depth;
        Buffer.add_string b "</outline>\n"
  in
  let root_count = List.length roots in
  List.iteri (fun index root -> node 2 (index = root_count - 1) root) roots;
  Buffer.add_string b "  </body>\n</opml>";
  Buffer.contents b



(* Inline markdown-subset -> html, on already-escaped text — bold,
   italic, strike, mark, ins, code, links, page refs, tags, sub/sup,
   latex spans. Approximates cljs export-helper's mldoc inline walk. *)
let rec inline_html s =
  let n = String.length s in
  let b = Buffer.create (n + 64) in
  let has sub i =
    i + String.length sub <= n
    && String.sub s i (String.length sub) = sub
  in
  let has_unescaped sub i = has sub i && not (escaped s i) in
  let emphasis_open sub i =
    has_unescaped sub i
    && i + String.length sub < n
    && not (space_char s.[i + String.length sub])
  in
  let ascii_alnum c =
    (c >= 'a' && c <= 'z')
    || (c >= 'A' && c <= 'Z')
    || (c >= '0' && c <= '9')
  in
  let underscore_open sub i =
    emphasis_open sub i && (i = 0 || not (ascii_alnum s.[i - 1]))
  in
  let backtick_run_at i =
    let rec scan j = if j < n && s.[j] = '`' then scan (j + 1) else j - i in
    scan i
  in
  let code_close_at start run =
    let marker = String.make run '`' in
    let rec scan j =
      if j + run > n then -1
      else if String.sub s j run = marker then j
      else scan (j + 1)
    in
    scan start
  in
  let skip_code scan j =
    if s.[j] = '`' && not (escaped s j) then begin
      let run = backtick_run_at j in
      let close = code_close_at (j + run) run in
      if close >= 0 then scan (close + run) else scan (j + run)
    end
    else scan (j + 1)
  in
  let find_underscore_close sub start =
    let len = String.length sub in
    let rec scan j =
      if j + len > n then -1
      else if
        String.sub s j len = sub
        && s.[j - 1] <> ' '
        && (j + len >= n || not (ascii_alnum s.[j + len]))
      then j
      else skip_code scan j
    in
    scan start
  in
  let find_close_skip_code close start =
    let len = String.length close in
    let rec scan j =
      if j + len > n then -1
      else if String.sub s j len = close then j
      else skip_code scan j
    in
    scan start
  in
  let find_from sub j =
    let ls = String.length sub in
    let rec go k =
      if k + ls > n then -1
      else if String.sub s k ls = sub then k
      else go (k + 1)
    in
    go j
  in
  let is_word c =
    (c >= 'a' && c <= 'z')
    || (c >= 'A' && c <= 'Z')
    || (c >= '0' && c <= '9')
    || c = '-' || c = '_'
  in
  let wrapped_start_at open_ close i =
    if has open_ i then begin
      let lo = String.length open_ in
      let j = find_from close (i + lo) in
      j > i + lo
    end
    else false
  in
  let bracket_link_start_at i =
    if i < n && s.[i] = '[' then begin
      let j = find_from "](" (i + 1) in
      if j > i + 1 then begin
        let k = find_from ")" (j + 2) in
        k > j + 2
      end
      else false
    end
    else false
  in
  let image_link_start_at i =
    if has "![" i then begin
      let j = find_from "](" (i + 2) in
      if j > i + 2 then begin
        let k = find_from ")" (j + 2) in
        k > j + 2
      end
      else false
    end
    else false
  in
  let footnote_ref_start_at i =
    if has "[^" i then begin
      let j = find_from "]" (i + 2) in
      j > i + 2
    end
    else false
  in
  let markup_start_at i =
    if i >= n then false
    else
      wrapped_start_at "[[" "]]" i || image_link_start_at i
      || footnote_ref_start_at i || bracket_link_start_at i
      || emphasis_open "**" i || emphasis_open "__" i
      || emphasis_open "^^" i || wrapped_start_at "~~" "~~" i
      || wrapped_start_at "==" "==" i || wrapped_start_at "$$" "$$" i
      || inline_math_close s i >= 0
      || wrapped_start_at "{{" "}}" i || wrapped_start_at "_{" "}" i
      || wrapped_start_at "^{" "}" i || wrapped_start_at "`" "`" i
      || emphasis_open "*" i || underscore_open "_" i
      || (s.[i] = '#' && i + 1 < n && is_word s.[i + 1])
  in
  let skip_markup_separator i =
    if i < n && s.[i] = ' ' then begin
      let rec scan j = if j < n && s.[j] = ' ' then scan (j + 1) else j in
      let after_spaces = scan i in
      if markup_start_at after_spaces then after_spaces else i
    end
    else i
  in
  let rec emit i =
    if i < n then begin
      let continue next = emit (skip_markup_separator next) in
      let wrapped open_ close emit_inner =
        if has open_ i then begin
          let lo = String.length open_ in
          let j = find_from close (i + lo) in
          if j > i + lo then begin
            emit_inner (String.sub s (i + lo) (j - i - lo));
            continue (j + String.length close);
            true
          end
          else false
        end
        else false
      in
      let esc s = html_text b s in
      let raw_tag open_ close pre post =
        wrapped open_ close (fun inner ->
            Buffer.add_string b pre;
            esc inner;
            Buffer.add_string b post)
      in
      let nested_tag open_ close pre post =
        if has open_ i then begin
          let lo = String.length open_ in
          let j = find_close_skip_code close (i + lo) in
          if j > i + lo then begin
            Buffer.add_string b pre;
            Buffer.add_string b (inline_html (String.sub s (i + lo) (j - i - lo)));
            Buffer.add_string b post;
            continue (j + String.length close);
            true
          end
          else false
        end
        else false
      in
      let nested_underscore_tag marker pre post =
        if underscore_open marker i then begin
          let len = String.length marker in
          let close = find_underscore_close marker (i + len) in
          if close > i + len then begin
            Buffer.add_string b pre;
            Buffer.add_string b (inline_html (String.sub s (i + len) (close - i - len)));
            Buffer.add_string b post;
            continue (close + len);
            true
          end
          else false
        end
        else false
      in
      let step =
        if has "@@html:" i then begin
          let prefix_len = String.length "@@html:" in
          let close = find_from "@@" (i + prefix_len) in
          if close > i + prefix_len then begin
            (* HTML export snippets intentionally contribute their raw HTML
               payload, matching hosted master's Export_Snippet output. *)
            Buffer.add_substring b s i (close + 2 - i);
            continue (close + 2);
            true
          end
          else false
        end
        else if has "$$" i then
          wrapped "$$" "$$" (fun inner ->
              Buffer.add_string b "<span>$$";
              esc inner;
              Buffer.add_string b "$$</span>")
        else if inline_math_close s i >= 0 then begin
          let close = inline_math_close s i in
          Buffer.add_string b "<span>$";
          html_text b (String.sub s (i + 1) (close - i - 1));
          Buffer.add_string b "$</span>";
          continue (close + 1);
          true
        end
        else if has "`" i then raw_tag "`" "`" "<code>" "</code>"
        else if s.[i] = '<' && not (escaped s i) then begin
          let close = find_char_from s '>' (i + 1) in
          if close > i + 1 then begin
            let inner = String.sub s (i + 1) (close - i - 1) in
            match angle_quick_link inner with
            | Some (protocol, link) ->
                Buffer.add_string b "<a href=\"";
                esc_attr b (protocol ^ "://" ^ link);
                Buffer.add_string b "\">";
                Buffer.add_string b inner;
                Buffer.add_string b "</a>";
                continue (close + 1);
                true
            | None -> (
                match timestamp_at s i with
                | Some (timestamp, stop) ->
                    Buffer.add_string b "<span>";
                    Buffer.add_string b timestamp;
                    Buffer.add_string b "</span>";
                    continue stop;
                    true
                | None -> (
                    match raw_html_pair_at s i with
                    | Some stop ->
                        continue stop;
                        true
                    | None -> (
                        match angle_email inner with
                        | Some email ->
                            esc email;
                            continue (close + 1);
                            true
                        | None -> false)))
          end
          else false
        end
        else if (
          match prefixed_timestamp_at s i with
          | Some (timestamp, stop) ->
              Buffer.add_string b "<span>";
              Buffer.add_string b timestamp;
              Buffer.add_string b "</span>";
              continue stop;
              true
          | None -> false)
        then true
        else if emphasis_open "**" i then nested_tag "**" "**" "<b>" "</b>"
        else if underscore_open "__" i then nested_underscore_tag "__" "<b>" "</b>"
        else if emphasis_open "^^" i then nested_tag "^^" "^^" "<mark>" "</mark>"
        else if emphasis_open "~~" i then nested_tag "~~" "~~" "<del>" "</del>"
        else if emphasis_open "==" i then nested_tag "==" "==" "<mark>" "</mark>"
        else if has "[[" i then
          wrapped "[[" "]]" (fun inner ->
              Buffer.add_string b "<a>[[";
              esc inner;
              Buffer.add_string b "]]</a>")
        else if has "![" i then begin
          let j = find_from "](" (i + 2) in
          if j > i + 2 then begin
            let k = find_from ")" (j + 2) in
            if k > j + 2 then begin
              Buffer.add_string b "<img alt=\"";
              esc_attr b (String.sub s (i + 2) (j - i - 2));
              Buffer.add_string b "\" src=\"";
              esc_attr b (String.sub s (j + 2) (k - j - 2));
              Buffer.add_string b "\"/>";
              continue (k + 1);
              true
            end
            else false
          end
          else false
        end
        else if has "[^" i then begin
          let j = find_from "]" (i + 2) in
          if j > i + 2 then begin
            let name = String.sub s (i + 2) (j - i - 2) in
            Buffer.add_string b "<sup><a href=\"#fnd.";
            esc_attr b name;
            Buffer.add_string b "\">";
            esc name;
            Buffer.add_string b "</a></sup>";
            continue (j + 1);
            true
          end
          else false
        end
        else if s.[i] = '[' then begin
          match cookie_at s i with
          | Some stop ->
              Buffer.add_string b "<span>";
              esc (String.sub s i (stop - i));
              Buffer.add_string b "</span>";
              continue stop;
              true
          | None -> (
          match timestamp_at s i with
          | Some (timestamp, stop) ->
              Buffer.add_string b "<span>";
              Buffer.add_string b timestamp;
              Buffer.add_string b "</span>";
              continue stop;
              true
          | None ->
              let j = find_from "](" (i + 1) in
              if j > i + 1 then begin
                let k = find_from ")" (j + 2) in
                if k > j + 2 then begin
                  Buffer.add_string b "<a href=\"";
                  esc_attr b (String.sub s (j + 2) (k - j - 2));
                  Buffer.add_string b "\">";
                  esc (String.sub s (i + 1) (j - i - 1));
                  Buffer.add_string b "</a>";
                  continue (k + 1);
                  true
                end
                else false
              end
              else false)
        end
        else if has "{{" i then
          wrapped "{{" "}}" (fun inner ->
              Buffer.add_string b "<code>";
              esc (normalized_macro_text inner);
              Buffer.add_string b "</code>")
        else if has "_{" i then raw_tag "_{" "}" "<sub>" "</sub>"
        else if has "^{" i then raw_tag "^{" "}" "<sup>" "</sup>"
        else if emphasis_open "*" i then nested_tag "*" "*" "<i>" "</i>"
        else if underscore_open "_" i then nested_underscore_tag "_" "<i>" "</i>"
        else if s.[i] = '#' && i + 1 < n && is_word s.[i + 1] then begin
          let tag_delims = [ ','; ';'; '.'; '!'; '?'; '\''; '"'; ':'; '#' ] in
          let j = ref (i + 1) in
          let scanning = ref true in
          while !scanning && !j < n do
            let c = s.[!j] in
            if space_char c || c = '[' then scanning := false
            else if
              List.mem c tag_delims
              && (!j + 1 >= n || space_char s.[!j + 1])
            then scanning := false
            else incr j
          done;
          let tag = String.sub s (i + 1) (!j - i - 1) in
          Buffer.add_string b "<a>#";
          esc tag;
          Buffer.add_string b "</a>";
          continue !j;
          true
        end
        else false
      in
      if not step then begin
        if s.[i] = '\\' && i + 1 < n then begin
          let letter c =
            (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
          in
          let rec name_end j =
            if j < n && letter s.[j] then name_end (j + 1) else j
          in
          let stop = name_end (i + 1) in
          if stop > i + 1 then begin
            let name = String.sub s (i + 1) (stop - i - 1) in
            let stop =
              if stop + 1 < n && s.[stop] = '{' && s.[stop + 1] = '}' then
                stop + 2
              else stop
            in
            (match entity_unicode name with
             | Some unicode -> Buffer.add_string b unicode
             | None -> html_text b name);
            emit stop
          end
          else if
            List.mem s.[i + 1]
              [ '*'; '_'; '`'; '['; ']'; '('; ')'; '#'; '~'; '^'; '+'; '\\'; '{'; '}' ]
          then begin
            html_text b (String.make 1 s.[i + 1]);
            emit (i + 2)
          end
          else begin
            html_text b (String.make 1 s.[i]);
            emit (i + 1)
          end
        end
        else begin
          html_text b (String.make 1 s.[i]);
          emit (i + 1)
        end
      end
    end
  in
  emit 0;
  Buffer.contents b

let html_footnote_content first lines =
  String.concat "<br/>" (List.map inline_html (first :: lines))

let add_html_footnote b name first lines =
  Buffer.add_string b "<div>";
  Buffer.add_string b (html_footnote_content first lines);
  Buffer.add_string b "<sup id=\"fnd.";
  esc_attr b name;
  Buffer.add_string b "\">";
  html_text b name;
  Buffer.add_string b "↩</sup></div>"

let html ~indent_unit ?(removals = no_removals) ?(level = None) content =
  let roots =
    tree_of_content ~indent_unit
      (transform_content removals (strip_ignored_org_blocks content))
    |> keep_only_level level
  in
  let b = Buffer.create 1024 in
  Buffer.add_string b "<ul>\n";
  let add_text_paragraph ~boundary lines =
    Buffer.add_string b "<p>";
    let pending_breaks = ref 0 in
    let seen_text = ref false in
    List.iter
      (fun line ->
        if line = "" then incr pending_breaks
        else begin
          if !seen_text then Buffer.add_string b "<br/>";
          for _ = 1 to !pending_breaks do
            Buffer.add_string b "<br/>"
          done;
          pending_breaks := 0;
          seen_text := true;
          Buffer.add_string b (inline_html (rtrim line))
        end)
      lines;
    if boundary then begin
      if !seen_text then Buffer.add_string b "<br/>";
      for _ = 1 to !pending_breaks do
        Buffer.add_string b "<br/>"
      done
    end;
    Buffer.add_string b "</p>"
  in
  let add_fence language lines =
    Buffer.add_string b "<pre";
    (match language with
     | Some language ->
         Buffer.add_string b " data-lang=\"";
         esc_attr b language;
         Buffer.add_string b "\""
     | None -> ());
    Buffer.add_string b ">";
    List.iter
      (fun line ->
        if Str_util.trim line = "" then Buffer.add_string b "  "
        else html_text b (rtrim line);
        Buffer.add_string b "\n")
      lines;
    Buffer.add_string b "</pre>"
  in
  let add_quote depth lines =
    Buffer.add_string b "<blockquote>\n";
    pad b (depth + 2);
    Buffer.add_string b "<p>";
    List.iter
      (fun line ->
        if Str_util.trim line <> "" then
          Buffer.add_string b (inline_html (rtrim (strip_outline_prefix line)));
        Buffer.add_string b "<br/>")
      lines;
    Buffer.add_string b "</p>\n";
    pad b (depth + 1);
    Buffer.add_string b "</blockquote>"
  in
  let add_latex lines =
    Buffer.add_string b "<pre>";
    List.iteri
      (fun index line ->
        if index > 0 then Buffer.add_string b "<br/>";
        html_text b (rtrim (strip_outline_prefix line)))
      lines;
    Buffer.add_string b "</pre>"
  in
  let table_cells line =
    let line = Str_util.trim (strip_outline_prefix line) in
    let len = String.length line in
    let line =
      if len > 0 && line.[0] = '|' then String.sub line 1 (len - 1) else line
    in
    let len = String.length line in
    let line =
      if len > 0 && line.[len - 1] = '|' then String.sub line 0 (len - 1)
      else line
    in
    String.split_on_char '|' line |> List.map Str_util.trim
  in
  let separator_cells cells =
    cells <> []
    && List.for_all
         (fun cell ->
           cell <> ""
           && String.for_all
                (fun c -> c = '-' || c = ':' || c = ' ')
                cell
           && String.contains cell '-')
         cells
  in
  let add_table rows =
    Buffer.add_string b "<table style=\"width:100%\">";
    let header_done = ref false in
    let emitted_row = ref false in
    List.iter
      (fun row ->
        let cells = table_cells row in
        if not (separator_cells cells) then begin
          let cell_tag = if !header_done then "td" else "th" in
          Buffer.add_string b "<tr>";
          List.iter
            (fun cell ->
              Buffer.add_char b '<';
              Buffer.add_string b cell_tag;
              Buffer.add_char b '>';
              Buffer.add_string b (inline_html cell);
              Buffer.add_string b "</";
              Buffer.add_string b cell_tag;
              Buffer.add_char b '>')
            cells;
          Buffer.add_string b "</tr>";
          header_done := true;
          emitted_row := true
        end)
      rows;
    if not !emitted_row then Buffer.add_string b "<tr/>";
    Buffer.add_string b "</table>"
  in
  let add_html_segments depth segments trailing_boundary =
    let segment_count = List.length segments in
    List.iteri
      (fun segment_index segment ->
        match segment with
        | Html_text_segment lines ->
            add_text_paragraph
              ~boundary:(segment_index + 1 < segment_count || trailing_boundary)
              lines
        | Html_fence_segment (language, lines) -> add_fence language lines
        | Html_quote_segment lines -> add_quote depth lines
        | Html_table_segment rows -> add_table rows
        | Html_raw_html_segment -> ()
        | Html_hr_segment -> Buffer.add_string b "<hr/>"
        | Html_latex_segment lines -> add_latex lines)
      segments
  in
  let head_structured_segments text parts =
    let lines =
      match parts with
      | [] -> Some []
      | [ Paragraph_part lines ] -> Some lines
      | _ -> None
    in
    match lines with
    | Some lines -> (
        match split_html_line_segments (text :: lines) with
        | Html_text_segment _ :: _ | [] -> None
        | segments -> Some segments)
    | None -> None
  in
  let rec node depth final_block (n : node) =
    pad b depth;
    (match n.text, n.parts with
     | "", [ Footnote_part (name, first, lines) ] ->
         Buffer.add_string b "<li>\n";
         pad b (depth + 1);
         add_html_footnote b name first lines;
         Buffer.add_string b "\n";
         pad b depth;
         Buffer.add_string b "</li>\n"
     | _ -> (
         match head_structured_segments n.text n.parts with
         | Some segments ->
             Buffer.add_string b "<li>\n";
             let segment_count = List.length segments in
             List.iteri
               (fun segment_index segment ->
                 match segment with
                 | Html_raw_html_segment -> ()
                 | segment ->
                     pad b (depth + 1);
                     (match segment with
                      | Html_text_segment lines ->
                          add_text_paragraph
                            ~boundary:(segment_index + 1 < segment_count || not final_block)
                            lines
                      | Html_fence_segment (language, lines) ->
                          add_fence language lines
                      | Html_quote_segment lines -> add_quote depth lines
                      | Html_table_segment rows -> add_table rows
                      | Html_raw_html_segment -> ()
                      | Html_hr_segment -> Buffer.add_string b "<hr/>"
                      | Html_latex_segment lines -> add_latex lines);
                     Buffer.add_string b "\n")
               segments;
             pad b depth;
             Buffer.add_string b "</li>\n"
         | None ->
             let inline = inline_html n.text in
             let empty_text_paragraph =
               match n.text, n.parts with
               | "", [ Paragraph_part lines ] -> (
                   match split_html_line_segments lines with
                   | [ Html_text_segment _ ] -> Some lines
                   | _ -> None)
               | _ -> None
             in
             if inline = "" && n.parts = [] then Buffer.add_string b "<li/>\n"
             else
               match empty_text_paragraph with
               | Some lines ->
                   (* Pretty-printed master output puts an element-only li on
                      separate lines when there is no head text node. *)
                   Buffer.add_string b "<li>\n";
                   pad b (depth + 1);
                   add_html_segments depth
                     (split_html_line_segments lines)
                     (n.kids <> [] || not final_block);
                   Buffer.add_string b "\n";
                   pad b depth;
                   Buffer.add_string b "</li>\n"
               | None ->
                   Buffer.add_string b "<li>";
                   Buffer.add_string b inline;
                   let part_count = List.length n.parts in
                   List.iteri
                     (fun part_index part ->
                       match part with
                       | Paragraph_part lines ->
                           add_html_segments depth
                             (split_html_line_segments lines)
                             (part_index + 1 < part_count || n.kids <> []
                              || not final_block)
                       | Footnote_part (name, first, lines) ->
                           add_html_footnote b name first lines)
                     n.parts;
                   Buffer.add_string b "</li>\n"));
    match n.kids with
    | [] -> ()
    | kids ->
        pad b depth;
        Buffer.add_string b "<ul>\n";
        let last_index = List.length kids - 1 in
        List.iteri
          (fun index kid -> node (depth + 1) (final_block && index = last_index) kid)
          kids;
        pad b depth;
        Buffer.add_string b "</ul>\n"
  in
  let last_index = List.length roots - 1 in
  List.iteri (fun index root -> node 1 (index = last_index) root) roots;
  Buffer.add_string b "</ul>";
  Buffer.contents b
