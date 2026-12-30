open Block_commands

let link ~state ~dispatch =
  let from, to_ = selected state in
  let text = State.slice_doc state ~from ~to_ () in
  let link, offset =
    match U.to_utf8_result text with
    | Ok url when Str_util.is_url url -> U.of_utf8 (Str_util.markdown_link ~label:"" url), 1
    | _ -> U.concat [U.of_utf8 "["; text; U.of_utf8 "]()"],
         (if from = to_ then 1 else U.length text + 3) in
  let head = from + offset in
  replace state dispatch ~from ~to_ ~anchor:head ~head link

(* editor/follow-link: the link construct around the caret — [[title]],
   [text](url) or a bare http(s):// token *)
let link_at_caret buf pos =
  let n = String.length buf in
  let http_at s i =
    Str_util.starts_at_ci s i "http://" || Str_util.starts_at_ci s i "https://"
  in
  let rec skip_space i =
    if i < n then match buf.[i] with
      | ' ' | '\t' | '\n' | '\r' | '\012' -> skip_space (i + 1)
      | _ -> i
    else i
  in
  (* A completed outer title owns its nested refs. Keep the inner match
     until the outer closes, since the user may still be typing it. *)
  let rec page_at i opens found =
    if i + 1 >= n || (i > pos && opens = []) then found
    else if Str_util.starts_at buf i "[[" then
      let title = skip_space (i + 2) in
      page_at title ((i, title) :: opens) found
    else match opens with
      | (first, title) :: rest when Str_util.starts_at buf i "]]" ->
          let stop = i + 2 in
          let found =
            if first <= pos && pos <= stop then Some (title, i) else found in
          page_at stop rest found
      | (_, title) :: _ when Str_util.starts_at buf i "][" && http_at buf title ->
          (* An Org label can itself begin with a bracket. *)
          page_at (i + 2) opens found
      | _ -> page_at (i + 1) opens found
  in
  let page = Option.map (fun (first, last) ->
      String.trim (String.sub buf first (last - first))) (page_at 0 [] None) in
  match page with
  | Some t when t <> "" ->
      (match String.index_opt t ']' with
       | Some close when close + 1 < String.length t && t.[close + 1] = '[' ->
           let target = String.sub t 0 close in
           if http_at target 0
           then Some (`Url target)
           else Some (`Page t)
       | _ -> Some (`Page t))
  | _ -> (
      let md =
        match String.rindex_from_opt buf (min pos (n - 1)) '[' with
        | None -> None
        | Some o -> (
            match Option.bind (Str_util.index_from buf o "](")
                    (fun i -> Str_util.markdown_destination buf (i + 2)) with
            | Some (url, stop) when pos <= stop + 1 -> Some url
            | _ -> None)
      in
      match md with
      | Some u when u <> "" -> Some (`Url u)
      | _ -> (
          let is_break c = c = ' ' || c = '\n' || c = '\t' in
          let l = ref pos and r = ref pos in
          while !l > 0 && not (is_break buf.[!l - 1]) do
            decr l
          done;
          while !r < n && not (is_break buf.[!r]) do
            incr r
          done;
          let tok = String.sub buf !l (!r - !l) in
          if
            String.length tok > 8
            && (String.starts_with ~prefix:"http://" tok
               || String.starts_with ~prefix:"https://" tok)
          then Some (`Url tok)
          else if String.length tok > 1 && tok.[0] = '#' then
            let tag = String.sub tok 1 (String.length tok - 1) in
            if Str_util.starts_with_ci tag "[[" && Str_util.ends_with tag "]]"
            then Some (`Page (String.sub tag 2 (String.length tag - 4)))
            else Some (`Page tag)
          else None))

let link_selection source lo hi =
  let n = String.length source in
  let rec scan i start =
    if i >= n || (i > lo && start = None) then `Outside else
    match source.[i], start with
    | '\n', _ -> scan (i + 1) None
    | '[', None -> scan (i + 1) (Some i)
    | ']', Some first when Str_util.starts_at source i "](" ->
        (match Str_util.markdown_destination source (i + 2) with
         | Some (_, stop) ->
             if i + 2 <= lo && hi <= stop then `Destination
             else if first <= lo && hi <= stop + 1 then `Link
             else scan (stop + 1) None
         | None -> scan (i + 2) None)
    | _ -> scan (i + 1) start
  in
  scan 0 None

let enclosed_at source pos left right =
  let left_len = String.length left and right_len = String.length right in
  pos >= left_len
  && pos + right_len <= String.length source
  && Str_util.starts_at source (pos - left_len) left
  && Str_util.starts_at source pos right

let block_ref_id text =
  let n = String.length text in
  if n = 40 && Str_util.starts_with text "((" && Str_util.ends_with text "))"
     && Wire.is_canonical_uuid_string (String.sub text 2 36)
  then Some (String.sub text 2 36)
  else None

let paste ~source ~lo ~hi text =
  let selected = String.sub source lo (hi - lo) in
  let text_url = Str_util.is_url text and selected_url = Str_util.is_url selected in
  match block_ref_id text with
  | Some uuid when lo = hi && enclosed_at source lo "((" "))" -> Some uuid
  | _ when String.trim selected <> "" && (text_url || selected_url) ->
      Some (match link_selection source lo hi with
        | `Destination when text_url -> Str_util.escape_markdown_destination text
        | `Destination | `Link -> text
        | `Outside when text_url && selected_url -> text
        | `Outside when selected_url -> Str_util.markdown_link ~label:text selected
        | `Outside -> Str_util.markdown_link ~label:selected text)
  | _ -> None

let form ~image ~url ~label =
  let label = if label = "" then url else label in
  (if image then "!" else "") ^ Str_util.markdown_link ~label url

type rules =
  { target : string -> int -> [ `Page of string | `Url of string ] option
  ; paste : source:string -> lo:int -> hi:int -> string -> string option
  ; form : image:bool -> url:string -> label:string -> string }

let rules : (rules, rules option) Cm.Facet.t = provider ()
let extension = Cm.Extension.group
    [ register "editor/insert-link" link; Cm.Facet.of_ rules {target = link_at_caret; paste; form} ]
let get state = State.facet state rules
