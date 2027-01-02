open Datascript

type pos = { start : int; stop : int }

type item =
  | Heading of { level : int; heading : int option; unordered : bool; pos : pos }
  | Drawer of (string * string) list * pos
  | Other of string * int option

let config =
  Gp_mldoc.default_config_map "markdown"
  @ [ "enable_drawers", Wire.Bool true; "parse_marker", Wire.Bool false;
      "parse_priority", Wire.Bool false ]
  |> Gp_mldoc.wire_obj |> Json.stringify

let item_of_ast = function
  | Vector [Vector (String kind :: fields); meta] ->
      let start = Clj_value.map_get_int meta "start_pos" in
      (match kind, fields, start, Clj_value.map_get_int meta "end_pos" with
       | "Heading", data :: _, Some start, Some stop ->
           let level = Option.value (Clj_value.map_get_int data "level") ~default:1 in
           let heading = Clj_value.map_get_int data "size" in
           let unordered = Option.value (Clj_value.map_get_bool data "unordered") ~default:true in
           Heading { level; heading; unordered; pos = { start; stop } }
       | "Property_Drawer", Vector entries :: _, Some start, Some stop ->
           let pairs = List.filter_map (function
             | Vector (String key :: String value :: _) -> Some (key, value)
             | _ -> None) entries in
           Drawer (pairs, { start; stop })
       | _ -> Other (kind, start))
  | _ -> Other ("?", None)

type node = {
  title : string;
  level : int;
  heading : int option;
  properties : (string * string) list;
  children : int list ref;
}

let is_space = function ' ' | '\t' | '\n' | '\r' -> true | _ -> false

let strip_heading_marker title =
  let length = String.length title in
  let rec hashes index =
    if index < length && title.[index] = '#' then hashes (index + 1)
    else index
  in
  let index = hashes 0 in
  if index > 0 && index <= 6 then
    let rec spaces i =
      if i < length && is_space title.[i] then spaces (i + 1) else i
    in
    String.sub title (spaces index) (length - spaces index)
  else title

(* mldoc identifies valid block-reference UUIDs, including occurrences
   inside code. Normalize their occurrences only outside fenced blocks
   and inline code; reference counts do not identify those positions. *)
let fenced_mask title =
  let len = String.length title in
  let inside = Array.make (len + 1) false in
  let pos = ref 0 in
  let open_fence = ref ('\000', 0) in
  let contains text s e c =
    let rec loop i = i < e && (text.[i] = c || loop (i + 1)) in
    loop s
  in
  let only_spaces text s e =
    let rec loop i =
      i >= e
      || ((text.[i] = ' ' || text.[i] = '\t' || text.[i] = '\r')
          && loop (i + 1))
    in
    loop s
  in
  while !pos < len do
    let eol =
      match String.index_from_opt title !pos '\n' with
      | Some i -> i
      | None -> len
    in
    let s = ref !pos in
    while !s < eol && title.[!s] = ' ' && !s - !pos < 4 do
      incr s
    done;
    let c = if !s < eol then title.[!s] else '\000' in
    let run = ref !s in
    while !run < eol && title.[!run] = c do
      incr run
    done;
    let run_len = if c = '`' || c = '~' then !run - !s else 0 in
    let was_in = fst !open_fence <> '\000' in
    (match fst !open_fence with
     | '\000' ->
         (* Backtick fences may not carry a backtick in their info string. *)
         if run_len >= 3 && (c = '~' || not (contains title !run eol '`'))
         then open_fence := (c, run_len)
     | fc ->
         let _, flen = !open_fence in
         if c = fc && run_len >= flen && only_spaces title !run eol then
           open_fence := ('\000', 0));
    if was_in || fst !open_fence <> '\000' then
      for i = !pos to eol do
        inside.(i) <- true
      done;
    pos := eol + 1
  done;
  inside

(* Positions of `needle` outside fenced blocks and inline code spans — a
   code span opens on a backtick run and closes on an equal-length run.
   Outside code, a backslash escapes ASCII punctuation, so \` is literal;
   inside a code span backslashes are literal and cannot escape. *)
let is_ascii_punct c =
  (c >= '!' && c <= '/') || (c >= ':' && c <= '@')
  || (c >= '[' && c <= '`')
  || (c >= '{' && c <= '~')

let non_code_positions title inside needle =
  let len = String.length title in
  let nlen = String.length needle in
  let open_run = ref 0 in
  let positions = ref [] in
  let i = ref 0 in
  while !i < len do
    if inside.(!i) then incr i
    else if !i + nlen <= len && String.sub title !i nlen = needle then (
      if !open_run = 0 then positions := !i :: !positions;
      i := !i + nlen)
    else if
      !open_run = 0 && title.[!i] = '\\' && !i + 1 < len
      && is_ascii_punct title.[!i + 1]
    then i := !i + 2
    else if title.[!i] = '`' then (
      let j = ref !i in
      while !j < len && title.[!j] = '`' do
        incr j
      done;
      let run = !j - !i in
      if !open_run = 0 then open_run := run
      else if run = !open_run then open_run := 0;
      i := !j)
    else incr i
  done;
  List.rev !positions

let normalize_block_refs title =
  let references = Hashtbl.create 4 in
  Gp_mldoc.get_references ~text:title ~config
  |> Clj_value.coll_items
  |> List.filter_map Gp_block.get_file_block_reference
  |> List.iter (fun uuid -> Hashtbl.replace references uuid ());
  if Hashtbl.length references = 0 then title
  else
    let inside = fenced_mask title in
    Hashtbl.fold
      (fun uuid () title ->
        let needle = "((" ^ uuid ^ "))" in
        let positions = non_code_positions title inside needle in
        (* ((u)) and [[u]] have equal length, so positions stay valid. *)
        let bytes = Bytes.of_string title in
        let replacement = "[[" ^ uuid ^ "]]" in
        List.iter
          (fun p ->
            Bytes.blit_string replacement 0 bytes p
              (String.length needle))
          positions;
        Bytes.unsafe_to_string bytes)
      references title

let title_of_range payload ~start ~stop ~exclude_ranges ~level ~heading =
  let ranges = List.sort (fun (a, _) (b, _) -> compare a b) exclude_ranges in
  let rec parts cursor ranges =
    match ranges with
    | (s, e) :: rest when s < stop && e > start ->
        let s' = max s start and e' = min e stop in
        if s' > cursor then
          Gp_utf8.slice payload cursor ~end_:s' () :: parts e' rest
        else parts (max cursor e') rest
    | _ :: rest -> parts cursor rest
    | [] ->
        if cursor < stop then
          [ Gp_utf8.slice payload cursor ~end_:stop () ]
        else []
  in
  let text = String.concat "" (parts start ranges) in
  let text = Gp_text.remove_level_spaces text "markdown" "-" () in
  let text = Gp_mldoc.remove_indentation_spaces ~preserve_cr:true text (level + 1) false in
  let text = match heading with Some _ -> strip_heading_marker text | None -> text in
  Unicode.trim text
  |> normalize_block_refs

(* Leading complete blank lines carry no content. Leave the common
   non-blank first line untouched, including any indentation. *)
let strip_leading_blank_lines text =
  let length = String.length text in
  let rec blank_line_end index =
    if index >= length then -1
    else
      match text.[index] with
      | ' ' | '\t' -> blank_line_end (index + 1)
      | '\n' -> index + 1
      | '\r' when index + 1 < length && text.[index + 1] = '\n' -> index + 2
      | _ -> -1
  in
  let rec skip index =
    let next = blank_line_end index in
    if next < 0 then index else skip next
  in
  let start = skip 0 in
  if start = 0 then text else String.sub text start (length - start)

let of_markdown text =
  let text = strip_leading_blank_lines (Gp_utf8.strip_bom text) in
  let payload = Gp_utf8.encode text in
  let text_length = max_int in
  let items =
    Gp_mldoc.parse_json ~content:text ~config |> Json.parse
    |> Common_util.json_clj_of_wire |> Clj_value.coll_items
    |> List.map item_of_ast |> Array.of_list
  in
  let headings =
    let collected = ref [] in
    let pending = ref [] in
    let next_start = ref text_length in
    let first_heading_start = ref max_int in
    let others = ref [] in
    for i = Array.length items - 1 downto 0 do
      match items.(i) with
      | Drawer (pairs, pos) -> pending := (pairs, pos) :: !pending
      | Heading { level; heading; unordered; pos } ->
          let input_level =
            if Option.is_some heading && not unordered then 1 else level
          in
          let drawers = List.rev !pending in
          let exclude_ranges =
            List.map (fun (_, p) -> (p.start, p.stop)) drawers
          in
          let properties =
            List.concat_map (fun (pairs, _) -> pairs) drawers
          in
          let title =
            title_of_range payload ~start:pos.start ~stop:!next_start
              ~exclude_ranges ~level:input_level ~heading
          in
          collected :=
            {
              title;
              level = input_level;
              heading;
              properties;
              children = ref [];
            }
            :: !collected;
          pending := [];
          next_start := pos.start;
          first_heading_start := pos.start
      | Other (kind, start) -> others := (kind, start) :: !others
    done;
    (* Body nodes inside the outline (paragraphs, fenced code, quotes,
       tables) are verbatim multi-line block content — their source lands
       in the previous block's title slice. Only independent structure is
       rejected: an ordered List carries sibling items that must become
       separate blocks, so folding the raw "1. x" source into a title
       would lose them. Content before the first block is always lost. *)
    let dropped =
      !others
      |> List.filter_map (fun (kind, start) ->
             match (kind, start) with
             | "List", _ | "?", _ -> Some kind
             | _, Some start when start >= !first_heading_start -> None
             | _ -> Some kind)
    in
    (Array.of_list !collected, !pending, dropped)
  in
  let headings, leading_drawers, dropped = headings in
  let error message = Wire.Map [Wire.keyword "error", Wire.String message] in
  if dropped <> [] then
    error ("unsupported markdown content: " ^ String.concat ", " (List.rev dropped))
  else if leading_drawers <> [] then
    error "properties before the first block are not supported"
  else if Array.length headings = 0 then
    error "blocks markdown produced no blocks"
  else
    (* Temporary indices identify parents only within this outline. *)
    let levels = Array.mapi (fun i node ->
      [ "block/uuid", Int64 (Int64.of_int i);
        "block/level", Int64 (Int64.of_int node.level) ]) headings in
    let roots = ref [] in
    Gp_block.with_parents Nil (Array.to_list levels)
    |> List.iteri (fun i block ->
         match Block_map.attr_value block "block/parent" with
         | Some (Vector [Keyword "block/uuid"; Int64 parent]) ->
             let children = headings.(Int64.to_int parent).children in
             children := i :: !children
         | _ -> roots := i :: !roots);
    let rec to_block i =
      let node = headings.(i) in
      let properties = List.map (fun (key, value) ->
        Wire.Array [Wire.String key; Wire.String value]) node.properties in
      Wire.Map [
        Wire.keyword "title", Wire.String node.title;
        Wire.keyword "heading", Option.fold ~none:Wire.Nil ~some:(fun n -> Wire.Int n) node.heading;
        Wire.keyword "properties", Wire.Array properties;
        Wire.keyword "children", Wire.Array (List.rev_map to_block !(node.children)) ]
    in
    Wire.Array (List.rev_map to_block !roots)
