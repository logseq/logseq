(* logseq.graph-parser.property — file-graph property helpers. *)

let colons = "::"

let colons_org (property : string) : string = ":" ^ property ^ ":"

let properties_ast (block : Datascript.value) : bool =
  match block with
  | Datascript.Vector (Datascript.String t :: _) ->
    t = "Property_Drawer" || t = "Properties"
  | _ -> false

(* property/valid-property-name? *)
let valid_property_name_re1 = Regexp.compile "[\"|^|(|)|{|}]+"
let valid_property_name_re2 = Regexp.compile "^:#"

let valid_property_name (s : string) : bool =
  Edn_util.valid_edn_keyword s
  && not (Regexp.test valid_property_name_re1 s)
  && not (Regexp.test valid_property_name_re2 s)

let editable_linkable_built_in_properties =
  [ "alias"; "aliases"; "tags" ]

let editable_built_in_properties () =
  [ "title"; "icon"; "template"; "template-including-parent"; "public";
    "filters"; "exclude-from-graph-view"; "logseq.query/nlp-date";
    (* org-mode only *) "macro"; "filetags" ]
  @ editable_linkable_built_in_properties

let hidden_built_in_properties () =
  [ "custom-id"; "background_color"; "created_at"; "last_modified_at";
    "id"; "background-color"; "heading"; "collapsed";
    "created-at"; "updated-at"; "last-modified-at";
    "query-table"; "query-properties"; "query-sort-by"; "query-sort-desc";
    "ls-type"; "hl-type"; "hl-page"; "hl-stamp"; "hl-color"; "hl-value";
    "logseq.macro-name"; "logseq.macro-arguments"; "logseq.order-list-type";
    (* task markers *)
    "todo"; "doing"; "now"; "later"; "done" ]

let built_in_property_types : (string * string) list =
  [ "template-including-parent", "boolean"
  ; "public", "boolean"
  ; "exclude-from-graph-view", "boolean"
  ; "logseq.query/nlp-date", "boolean"
  ; "heading", "boolean"
  ; "collapsed", "boolean"
  ; "created-at", "integer"
  ; "created_at", "integer"
  ; "updated-at", "integer"
  ; "last-modified-at", "integer"
  ; "last_modified_at", "integer"
  ; "query-table", "boolean"
  ; "query-sort-desc", "boolean"
  ; "hl-page", "integer"
  ; "hl-stamp", "integer"
  ; "todo", "integer"
  ; "doing", "integer"
  ; "now", "integer"
  ; "later", "integer"
  ; "done", "integer" ]

let unparsed_built_in_properties () : string list =
  List.filter
    (fun k ->
      not
        (List.mem k editable_linkable_built_in_properties
         || List.mem_assoc k built_in_property_types))
    (hidden_built_in_properties () @ editable_built_in_properties ())

let properties_start = ":PROPERTIES:"
let properties_end = ":END:"

let properties_end_pattern =
  Regexp.compile (":END:" ^ "[\t\r ]*\n|(" ^ ":END:" ^ "\\s*$)")

let contains_properties (content : string) : bool =
  content <> ""
  && Common_util.str_includes content properties_start
  && Regexp.test properties_end_pattern content

(* cljs string/split-lines: split on \r?\n, dropping every trailing
   empty string (Java split semantics). *)
let split_lines (s : string) : string list =
  let raw = String.split_on_char '\n' s in
  let stripped =
    List.map
      (fun l ->
        let n = String.length l in
        if n > 0 && l.[n - 1] = '\r' then String.sub l 0 (n - 1) else l)
      raw
  in
  let rec drop_trailing_empty = function
    | [] -> []
    | "" :: tl -> drop_trailing_empty tl
    | l -> l
  in
  List.rev (drop_trailing_empty (List.rev stripped))

(* property/->new-properties *)
let to_new_properties (content : string) : string =
  if not (contains_properties content) then content
  else
    let lines = split_lines content in
    let index_of x xs =
      let rec go i = function
        | [] -> -1
        | y :: tl -> if y = x then i else go (i + 1) tl
      in
      go 0 xs
    in
    let start_idx = index_of properties_start lines in
    let end_idx = index_of properties_end lines in
    if start_idx >= 0 && end_idx > 0 && end_idx > start_idx then
      let before = List.filteri (fun i _ -> i < start_idx) lines in
      let middle =
        List.filteri (fun i _ -> i > start_idx && i < end_idx) lines
        |> List.map (fun text ->
               (* cljs (subs text 1) — throws on an empty drawer line. *)
               match Common_util.split_first ":"
                       (String.sub text 1 (String.length text - 1)) with
               | Some (k, v) ->
                 let k = Common_util.str_replace_all k "_" "-" in
                 let compare_k = Unicode.lowercase k in
                 let k =
                   if List.mem compare_k [ "id"; "custom_id"; "custom-id" ]
                   then "id"
                   else k
                 in
                 let k =
                   if compare_k = "last-modified-at" then "updated-at" else k
                 in
                 k ^ colons ^ " " ^ Unicode.trim v
               | None -> text)
      in
      let after = List.filteri (fun i _ -> i > end_idx) lines in
      String.concat "\n" (before @ middle @ after)
    else content

(* property/simplified-property? *)
let simplified_property_re = Regexp.compile "^\\s?[^ ]+::"

let simplified_property (line : string) : bool =
  Regexp.test simplified_property_re line

let drop_while f xs =
  let rec go = function
    | x :: rest when f x -> go rest
    | rest -> rest
  in
  go xs

(* property/remove-properties *)

let starts_with_upper s prefix =
  Common_util.str_starts_with (Unicode.uppercase s) prefix

(* Markdown fence regions are lexical code/math content. Drawer-shaped lines
   inside them must not be treated as property metadata. Track common
   backtick/tilde fences and the parser's $$ math fence before looking for
   drawer boundaries. *)
type fence_state =
  { fence_char : char
  ; fence_len : int }

let leading_run c s =
  let n = String.length s in
  let rec go i = if i < n && s.[i] = c then go (i + 1) else i in
  go 0

let fence_at_line line : fence_state option =
  let line = Unicode.trim line in
  if Common_util.str_starts_with line "$$" then
    Some { fence_char = '$'; fence_len = 2 }
  else
    let backticks = leading_run '`' line in
    let tildes = leading_run '~' line in
    if backticks >= 3 then Some { fence_char = '`'; fence_len = backticks }
    else if tildes >= 3 then Some { fence_char = '~'; fence_len = tildes }
    else None

let fence_closes state line =
  let line = Unicode.trim line in
  leading_run state.fence_char line >= state.fence_len

let markdown_fenced_lines (lines : string list) : bool array =
  let arr = Array.make (List.length lines) false in
  let rec go i state = function
    | [] -> ()
    | line :: rest ->
      (match state with
       | Some st ->
         Array.set arr i true;
         if fence_closes st line then go (i + 1) None rest
         else go (i + 1) state rest
       | None ->
         (match fence_at_line line with
          | Some st -> go (i + 1) (Some st) rest
          | None -> go (i + 1) None rest))
  in
  go 0 None lines;
  arr

let org_src_fenced_lines (lines : string list) : bool array =
  let arr = Array.make (List.length lines) false in
  let rec go i in_src = function
    | [] -> ()
    | line :: rest ->
      let upper = Unicode.uppercase (Unicode.trim line) in
      if in_src then (
        Array.set arr i true;
        go (i + 1) (not (Common_util.str_starts_with upper "#+END_SRC")) rest)
      else
        go (i + 1) (Common_util.str_starts_with upper "#+BEGIN_SRC") rest
  in
  go 0 false lines;
  arr

let remove_property_drawer_outside_fences ~(format : string) (lines : string list) : string list option =
  let line_count = List.length lines in
  let fenced =
    if format = "org" then org_src_fenced_lines lines
    else markdown_fenced_lines lines
  in
  let lines_array = Array.of_list lines in
  let line_at i = Array.get lines_array i in
  let drawer_start i =
    not (Array.get fenced i)
    && starts_with_upper (Common_util.str_triml (line_at i)) properties_start
  in
  let drawer_end i =
    not (Array.get fenced i)
    && starts_with_upper (Unicode.trim (line_at i)) properties_end
  in
  let rec find_start i =
    if i >= line_count then None
    else if drawer_start i then Some i
    else find_start (i + 1)
  in
  match find_start 0 with
  | None -> None
  | Some start_idx ->
    let rec find_end i =
      if i >= line_count then None
      else if drawer_end i then Some i
      else find_end (i + 1)
    in
    (match find_end (start_idx + 1) with
     | None -> None
     | Some end_idx ->
       let before = List.filteri (fun i _ -> i < start_idx) lines in
       let after = List.filteri (fun i _ -> i > end_idx) lines in
       let end_line = line_at end_idx in
       let remainder =
         Common_util.regex_replace
           (Regexp.compile ~caseless:true ":END:\\s?")
           ~replacement:"" end_line
       in
       let after =
         if Unicode.trim remainder = "" then after else remainder :: after
       in
       Some (before @ after))

let remove_markdown_simplified_properties ?marker lines =
  let first = match lines with first :: _ -> Unicode.trim first | [] -> "" in
  let first =
    match marker with
    | Some marker when Common_util.str_starts_with first marker
        && String.length first > String.length marker
        && List.mem first.[String.length marker] [ ' '; '\t' ] ->
      Unicode.trim
        (String.sub first (String.length marker)
           (String.length first - String.length marker))
    | _ -> first
  in
  let fence =
    if Common_util.str_starts_with first "```" then Some "```"
    else if Common_util.str_starts_with first "$$" then Some "$$"
    else None
  in
  let rec after_fence rev = function
    | [] -> None
    | line :: rest ->
      let rev = line :: rev in
      if Some (Unicode.trim line) = fence then
        Some (List.rev_append rev (drop_while simplified_property rest))
      else after_fence rev rest
  in
  let lines =
    match lines, fence with
    | first :: rest, Some _ ->
      (match after_fence [ first ] rest with
       | Some lines -> lines
       | None -> lines)
    | first :: _, None when simplified_property first ->
      drop_while simplified_property lines
    | first :: rest, None -> first :: drop_while simplified_property rest
    | [], _ -> []
  in
  String.concat "\n" lines

let remove_properties ?marker (format : string) (content : string) : string =
  if contains_properties content then
    let lines = split_lines content in
    match remove_property_drawer_outside_fences ~format lines with
    | Some lines -> String.concat "\n" lines
    | None when format <> "org" -> remove_markdown_simplified_properties ?marker lines
    | None -> content
  else if format <> "org" then
    remove_markdown_simplified_properties ?marker (split_lines content)
  else content

(* clock entries inside logbook drawers — parsed before removal so the
   db importer can optionally rebuild task-time history (off by default) *)

type clock_entry =
  { ce_start_ms : int64
  ; ce_end_ms : int64 option
  ; ce_printed_minutes : int option }

let clock_line_re =
  Regexp.compile
    "CLOCK:[^\\[]*\\[(\\d{4})-(\\d{2})-(\\d{2})[^\\d]*(\\d{2}):(\\d{2})(?::(\\d{2}))?\\](?:--\\[(\\d{4})-(\\d{2})-(\\d{2})[^\\d]*(\\d{2}):(\\d{2})(?::(\\d{2}))?\\])?(?:[ \\t]*=>[ \\t]*(\\d+):(\\d{2}))?"

let clock_ms ?(sec = "") y mo d h mi =
  let y = int_of_string y and mo = int_of_string mo and d = int_of_string d in
  let h = int_of_string h and mi = int_of_string mi in
  let sec = if sec = "" then 0 else int_of_string sec in
  (* days-from-civil (Howard Hinnant) -> unix ms, utc *)
  let y' = if mo <= 2 then y - 1 else y in
  let era = (if y' >= 0 then y' else y' - 399) / 400 in
  let yoe = y' - (era * 400) in
  let mp = (mo + 9) mod 12 in
  let doy = (153 * mp + 2) / 5 + d - 1 in
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy in
  let days = era * 146097 + doe - 719468 in
  Int64.(add (mul (of_int days) 86400000L) (of_int ((h * 3600000) + (mi * 60000) + (sec * 1000))))

let parse_clock_entries (content : string) : clock_entry list =
  let grp m i = match m.Regexp.groups.(i) with Some g -> g | None -> "" in
  let opt_grp m i = m.Regexp.groups.(i) in
  let in_logbook_lines =
    let rec collect acc in_drawer = function
      | [] -> List.rev acc
      | line :: rest ->
        let upper = Unicode.uppercase (Unicode.trim line) in
        if Common_util.str_starts_with upper ":LOGBOOK:" then
          collect acc true rest
        else if in_drawer && Common_util.str_starts_with upper ":END:" then
          collect acc false rest
        else if in_drawer then collect (line :: acc) true rest
        else collect acc false rest
    in
    collect [] false (split_lines content)
  in
  List.filter_map
    (fun line ->
      if not (Common_util.str_starts_with (Unicode.trim line) "CLOCK:") then None
      else
        match Regexp.exec clock_line_re line with
        | None -> Some { ce_start_ms = -1L; ce_end_ms = None; ce_printed_minutes = None }
        | Some m ->
          let start_ms =
            try clock_ms ~sec:(grp m 6) (grp m 1) (grp m 2) (grp m 3) (grp m 4) (grp m 5)
            with _ -> -1L
          in
          let end_ms =
            match opt_grp m 7 with
            | Some _ ->
              (try
                 Some
                   (clock_ms ~sec:(grp m 12) (grp m 7) (grp m 8) (grp m 9) (grp m 10)
                      (grp m 11))
               with _ -> None)
            | None -> None
          in
          let printed =
            match opt_grp m 13 with
            | Some hh ->
              (try Some (int_of_string hh * 60 + int_of_string (grp m 14))
               with _ -> None)
            | None -> None
          in
          Some { ce_start_ms = start_ms; ce_end_ms = end_ms; ce_printed_minutes = printed })
    in_logbook_lines

(* property/remove-logbook *)
let remove_logbook (content : string) : string =
  let lines = split_lines content in
  let acc, _in =
    List.fold_left
      (fun (acc, in_logbook) line ->
        let upper = Unicode.uppercase (Unicode.trim line) in
        if Common_util.str_starts_with upper ":LOGBOOK:" then (acc, true)
        else if in_logbook && Common_util.str_starts_with upper ":END:" then
          (acc, false)
        else if in_logbook then (acc, true)
        else (line :: acc, in_logbook))
      ([], false) lines
  in
  String.concat "\n" (List.rev acc)

(* property/remove-deadline-scheduled *)
let remove_deadline_scheduled (content : string) : string =
  let lines = split_lines content in
  match lines with
  | [ _ ] -> content
  | first_line :: rest_lines ->
    (* cljs #"(?i)(?:^|\\s)(DEADLINE|SCHEDULED):\\s+<[^>]*>" *)
    let re =
      Regexp.compile ~caseless:true "(?:^|\\s)(DEADLINE|SCHEDULED):\\s+<[^>]*>"
    in
    let rest_lines =
      List.filter_map
        (fun line ->
          let upper = Unicode.uppercase (Common_util.str_triml line) in
          if
            Common_util.str_starts_with upper "DEADLINE: "
            || Common_util.str_starts_with upper "SCHEDULED: "
          then
            let cleaned =
              Unicode.trim
                (Common_util.regex_replace re ~replacement:"" line)
            in
            if cleaned = "" then None else Some cleaned
          else Some line)
        rest_lines
    in
    String.concat "\n" (first_line :: rest_lines)
  | [] -> content
