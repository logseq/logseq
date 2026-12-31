open Block_commands
module S = String
open Block_syntax

type ac_kind =
    Slash | Page_ref | Tag_search
  | Template_search | Embed_ref | Emoji_search
let trigger_text_of_kind = function
  | Page_ref -> "[["
  | Embed_ref -> ""
  | Tag_search -> "#"
  | Emoji_search -> ":"
  | Slash | Template_search -> "/"
;;

let trigger_len_of_kind kind = S.length (trigger_text_of_kind kind)
let bracketed kind len = kind = Tag_search && len = S.length tag_ref_trigger

let query_closed_kind kind q =
  match kind with
  | Page_ref -> S.contains q ']'
  | Emoji_search ->
      not (S.for_all (function
        | 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' | '+' -> true
        | _ -> false) q)
  | Slash | Tag_search | Template_search | Embed_ref -> S.contains q '\n'
;;

let query_closed kind len q =
  query_closed_kind kind q
  || (bracketed kind len && S.contains q ']')
  (* An input event may insert the entire Org directive after the hash. *)
  || (kind = Tag_search && (q = " " || (not (bracketed kind len) && S.starts_with ~prefix:"+" q)))

let whitespace cp =
  (cp >= 0x09 && cp <= 0x0D) || cp = 0x20 || cp = 0xA0 || cp = 0x1680
  || (cp >= 0x2000 && cp <= 0x200A) || cp = 0x2028 || cp = 0x2029
  || cp = 0x202F || cp = 0x205F || cp = 0x3000 || cp = 0xFEFF

exception Unsupported_configured_input

let configured_blank units text =
  let rec blank index =
    index = S.length text ||
    let cp = Block_text.decode_cp units text index in
    whitespace cp
    && blank (index + Block_text.cp_len units text index) in
  blank 0

let configured_cjk cp =
  (cp >= 0x3040 && cp <= 0x30FF) || (cp >= 0x3400 && cp <= 0x4DBF)
  || (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0xF900 && cp <= 0xFAFF)
  || (cp >= 0xFF66 && cp <= 0xFF9F)

let configured_has_cjk units text =
  let rec has index =
    index < S.length text
    && (configured_cjk (Block_text.decode_cp units text index)
        || has (index + Block_text.cp_len units text index)) in
  has 0

let configured_concat ~units left right =
  let horizontal = function ' ' | '\t' | '\r' -> true | _ -> false in
  let end_ = ref (S.length left) and start = ref 0 in
  while !end_ > 0 && horizontal left.[!end_ - 1] do decr end_ done;
  while !start < S.length right && horizontal right.[!start] do incr start done;
  let left = S.sub left 0 !end_ in
  left ^ (if configured_blank units left || left.[S.length left - 1] = '\n' then "" else " ")
    ^ S.sub right !start (S.length right - !start)

let configured_last_index text pattern =
  if pattern = "" then Some (S.length text) else
  let rec find start found = match Str_util.index_from text start pattern with
    | None -> found
    | Some index -> find (index + 1) (Some index) in
  find 0 None

let configured_input ?(backward_pos = 0) ?(last_pattern = Some "/")
    ?end_pattern ?backward_truncate_number ?(only_breakline = false)
    ?(block_input = false) ?(at_block_start = false) ?(page_ref = false)
    ~units ~source ~caret value =
  let text =
    if block_input && not at_block_start && caret > 0
       && source.[caret - 1] <> '\n'
    then "\n" ^ value else value in
  let rewind ?(truncate = false) text count =
    match units with
    | Block_text.U16 ->
        let pos = max 0 (S.length text - count) in
        let boundary = Block_text.clamp_caret units text pos in
        if truncate && pos <> boundary then raise Unsupported_configured_input;
        boundary
    | Block_text.Bytes ->
        let rec back pos count =
          if count <= 0 || pos = 0 then pos else
          let prev = Block_text.prev_cp units text pos in
          let width = if Block_text.decode_cp units text prev > 0xFFFF then 2 else 1 in
          if truncate && count < width then raise Unsupported_configured_input;
          back prev (count - width) in
        back (S.length text) count in
  let pos = match end_pattern with
    | None -> caret
    | Some pattern ->
        Option.value (Str_util.index_from source caret pattern)
          ~default:caret in
  let last_pattern = if backward_truncate_number = None then last_pattern else None in
  let prefix = S.sub source 0 pos in
  let suffix = S.sub source pos (S.length source - pos) in
  let index = Option.bind last_pattern (configured_last_index prefix) in
  let cjk_adjacent =
    page_ref && configured_has_cjk units text
    && ((prefix <> "" && configured_cjk (Block_text.decode_cp units prefix
           (Block_text.prev_cp units prefix (S.length prefix))))
        || (suffix <> "" && configured_cjk (Block_text.decode_cp units suffix 0))) in
  let space = match last_pattern with
    | None -> false
    | Some pattern ->
        not (cjk_adjacent || Str_util.starts_with pattern "::" || Str_util.ends_with pattern "::"
             || Str_util.starts_with pattern "#[[" || Str_util.starts_with pattern "```"
             || Option.fold ~none:false ~some:(fun index ->
                  let before = S.sub prefix 0 index in
                  (Str_util.ends_with before "("
                   && Str_util.starts_with pattern "[[")
                  || (Str_util.ends_with before "#" && Str_util.starts_with pattern "[[")) index) in
  let concat left right = if space then configured_concat ~units left right else left ^ right in
  let prefix = match backward_truncate_number with
    | Some 0 -> prefix
    | Some count -> S.sub prefix 0 (rewind ~truncate:true prefix count) ^ text
    | None ->
        (match last_pattern, index with
         | None, _ -> prefix ^ text
         | Some pattern, _ when configured_blank units pattern -> concat prefix text
         | Some _, Some index -> concat (S.sub prefix 0 index) text
         | Some _, None -> prefix) in
  let suffix =
    if only_breakline && Str_util.starts_with suffix "\n" then
      S.sub suffix 1 (S.length suffix - 1)
    else suffix in
  let source = if configured_blank units suffix then prefix else concat prefix suffix in
  let pos = rewind prefix backward_pos in
  if not (configured_blank units text) && configured_blank units source then None
  else Some (source, pos)

let bare_slash_before_whitespace previous source pos =
  let after = pos + 1 in
  after < S.length source && source.[pos] = '/'
  && (pos = 0 || whitespace (previous pos))
  && String.trim (S.sub source after (S.length source - after)) = ""

let emoji_trigger_at previous runs source pos =
  source.[pos] = ':'
  && (pos = 0 || whitespace (previous pos))
  && not (Block_syntax.in_code runs pos)

type active = { kind : ac_kind; start : int; len : int }
type action = Ignore | Close | Start of ac_kind | Reference of int * int * bool
            | Update of string | Reset of string

let trigger ~source:v ~pos ~stop ~title_input ~previous ~runs =
  if pos < 1 || pos > S.length v then Ignore else
  let c = S.get v (pos - 1) in
  if c <> '/' && c <> '#' && c <> '[' && c <> ':' then Ignore else
  let two = pos >= 2 && S.get v (pos - 1) = S.get v (pos - 2) in
  (* cljs opens "/" / "#" menus when any line already starts
     with the trigger, or when the char starts a new word
     (preceded by space or tab); "#" also opens right after
     "]]" *)
  let line_starts_with ch =
    (S.length v > 0 && S.get v 0 = ch)
    ||
      let rec scan i =
        if i + 1 >= S.length v then false
        else if S.get v i = '\n' && S.get v (i + 1) = ch then true
        else scan (i + 1)
      in
      scan 0
  in
  let word_before =
    pos >= 2
    &&
      let p = S.get v (pos - 2) in
      p = ' ' || p = '\t'
  in
  let url_before () =
    (* A slash command immediately after a pasted or typed bare URL
       must remain reachable; treating "/" as literal text there
       makes conversion commands impossible without a space. *)
    let stop = pos - 1 in
    let rec start i =
      if i <= 0 then 0
      else
        let ch = S.get v (i - 1) in
        if ch = ' ' || ch = '\t' || ch = '\n' then i else start (i - 1)
    in
    let first = start stop in
    let len = stop - first in
    len > 7
    && (S.sub v first (min len 7) = "http://"
        || (len > 8 && S.sub v first 8 = "https://"))
  in
  let ref_before =
    pos >= 3 && S.get v (pos - 2) = ']' && S.get v (pos - 3) = ']'
  in
  if c = '/' && not title_input
     && (line_starts_with '/' || word_before || url_before ()) then
    Start Slash
  else if not title_input && c = ':' && emoji_trigger_at previous runs v (pos - 1) then
    Start Emoji_search
  else if c = '[' && two && not title_input then Reference (pos - 2, stop, true)
  else if
    c = '#' && (line_starts_with '#' || word_before || ref_before)
    && not (pos < S.length v && S.get v pos = '+')
  then Start Tag_search
  else Ignore

let change ~previous ~runs ~source ~pos ~stop ~title_input ~deleted active =
  match active with
  | None when deleted -> Ignore
  | None ->
      let existing =
        if title_input || pos <> stop then None
        else page_reference_at ~source runs pos in
      (match existing with
       | Some range -> Reference (range.start_off, pos, false)
       | None -> trigger ~previous ~runs ~source ~pos ~stop ~title_input)
  | Some {kind; start; len} ->
      let first = start + len in
      if start < 0 || pos < first || pos > S.length source then Close else
      let expected = if bracketed kind len then tag_ref_trigger else trigger_text_of_kind kind in
      let missing = len <> S.length expected || not (Str_util.starts_at source start expected) in
      if kind = Slash && not missing && bare_slash_before_whitespace previous source start then Close
      else
        let prior c = pos >= 2 && source.[pos - 2] = c in
        let bounded = pos < 2 || prior ' ' || prior '\n' in
        match (if deleted || pos = 0 then None else Some source.[pos - 1]) with
        | Some '/' when bounded -> Start Slash
        | Some '[' when prior '[' -> Reference (pos - 2, stop, true)
        | Some '#' when prior '#' -> Close
        | Some '#' when bounded -> Start Tag_search
        | _ when missing && (kind = Emoji_search || deleted) -> Close
        | _ when missing -> Reset (S.sub source 0 pos)
        | _ ->
            let q = S.sub source first (pos - first) in
            if query_closed kind len q then Close else Update q

(* Edits on either side of a title tag must stay outside the query. *)
let title_tag_matches source pos query =
  pos >= 0 && Str_util.starts_at source pos ("#" ^ query)

let position_closed ~source ~pos ~title_input ~query {kind; start; len} =
  if title_input then not (title_tag_matches source start query)
  else
    let first = start + len in
    first < 0 || pos < first || pos > S.length source
    || query_closed kind len (S.sub source first (pos - first))

let title_change ~before ~after ~caret ~pos ~len ~query =
  let matches s i = title_tag_matches s i query in
  let start = pos + len in
  let stop = start + S.length query in
  let delta = S.length after - S.length before in
  let next_stop = stop + delta in
  if not (matches before pos) then `Close
  else if caret >= start && caret <= next_stop
          && S.starts_with ~prefix:(S.sub before 0 start) after
          && S.ends_with ~suffix:(S.sub before stop (S.length before - stop)) after then
    let query = S.sub after start (next_stop - start) in
    if query_closed Tag_search len query then `Close else `Update query
  else if caret <= pos + delta then
    if matches after (pos + delta) then `Shift (pos + delta) else `Close
  else if matches after pos then `Ignore else `Close

let wrapped_end ~source ~first ~query = function
  | Some (lo, hi) when lo = first && hi - lo = S.length query
                       && Str_util.starts_at source hi "]]" -> Some (hi + 2)
  | _ -> None

let reference_end ~source ~runs ~first ~wrapped pos =
  match wrapped with
  | Some stop -> stop
  | None ->
      match page_reference_at ~source runs pos with
      | Some range when range.start_off + 2 = first -> range.end_off
      | _ when Str_util.starts_at source pos "]]" -> pos + 2
      | _ -> pos

let replacement_span ~source ~runs ~selection ~caret ~title_input ~query
    {kind; start; len} =
  let n = S.length source in
  let first = max 0 (min start n) in
  let pos =
    if title_input then min n (first + len + S.length query)
    else max first (min caret n) in
  let stop =
    if kind = Page_ref || bracketed kind len then
      let first = first + len in
      let wrapped = wrapped_end ~source ~first ~query selection in
      reference_end ~source ~runs ~first ~wrapped pos
    else pos in
  first, stop

let replace_trigger ~from ~to_ ~text ~back ~state ~dispatch =
  let head = from + U.length text - back in
  if back < 0 || head < from then invalid_arg "Invalid completion caret";
  replace ~user_event:"input.complete" state dispatch ~from ~to_ ~anchor:head ~head text

let closing = U.of_utf8 "]]"

let close_reference ~at ~state ~dispatch =
  let range = Selection.main (State.selection state) in
  let from = if Range.from range = at then Range.to_ range else at in
  if matches state from closing then false
  else replace ~user_event:"input.type" state dispatch ~from ~to_:from
      ~anchor:(Range.anchor range) ~head:(Range.head range) closing

(* Autocomplete handles activation/navigation; Tab is left to browser
   focus traversal while the editor action is active. *)
let owns_key = function
  | "Enter" | "Escape" | "ArrowUp" | "ArrowDown" | "Tab" -> true
  | _ -> false

type key_action = Move of int | Choose of bool | Dismiss | Prefix | Pass

let key ~resolve ~escape =
  match resolve ["auto-complete/next"; "auto-complete/prev"; "auto-complete/complete";
                 "auto-complete/meta-complete"; "auto-complete/shift-complete"] with
  | Keymap_data.Command "auto-complete/next" -> Move 1
  | Keymap_data.Command "auto-complete/prev" -> Move (-1)
  | Keymap_data.Command id -> Choose (id = "auto-complete/meta-complete")
  | Keymap_data.Prefix -> Prefix
  | Keymap_data.No_match -> if escape then Dismiss else Pass

type rules =
  { change : previous:(int -> int) -> runs:Edit_runs.run list -> source:string ->
      pos:int -> stop:int -> title_input:bool -> deleted:bool -> active option -> action
  ; key : resolve:(string list -> Keymap_data.key_match) -> escape:bool -> key_action
  ; close_reference : at:int -> State.command
  ; replace : from:int -> to_:int -> text:U.t -> back:int -> State.command }

let rules : (rules, rules option) Cm.Facet.t = provider ()
let extension = Cm.Facet.of_ rules { change; key; close_reference; replace = replace_trigger }
let get state = State.facet state rules
