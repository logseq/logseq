(* outliner-template — dynamic "<%var%>" template resolution for the
   :apply-template outliner op.
   Source: deps/outliner/src/logseq/outliner/template.cljs *)

open Datascript

let template_re = Regexp.compile "<%([^%].*?)%>"

(* cljs (.toLocaleTimeString d locale #js{:hour "2-digit" :minute
   "2-digit" :hourCycle "h23"}) — zero-padded 24h HH:MM. *)
let current_time () : string =
  let _, _, _, hour, minute, _, _ =
    Time.civil_fields
      (Time.civil_of_epoch_ms (Time.local_tz ())
         (Time.epoch_ms (Date_time_util.time_ms ())))
  in
  Printf.sprintf "%02d:%02d" hour minute

(* cljs (.setHours d 0 0 0 0) + (.setDate (+ (.getDate d) offset)) —
   local midnight of today shifted by offset days. *)
let date_with_day_offset (offset_days : int) : int64 =
  Date_time_util.plus Date_time_util.Days offset_days
    (Date_time_util.today_ms ())

let journal_day_of_offset (offset_days : int) : int =
  Date_time_util.date_to_int (date_with_day_offset offset_days)

(* Bound the offset before calendar arithmetic so oversized input stays text. *)
let relative_day_re = Regexp.compile {|^in\s+([0-9]{1,6})\s+days?$|}

let journal_offset = function
  | "today" -> Some 0
  | "yesterday" -> Some (-1)
  | "tomorrow" -> Some 1
  | variable ->
      Option.bind (Regexp.exec relative_day_re variable) (fun m ->
        Option.bind m.Regexp.groups.(1) int_of_string_opt)

(* journal-page-or-title — either an entity or a title string *)
type page_or_title =
  | Page_ent of entity
  | Page_title of string

let journal_page_or_title (db : db) (offset_days : int) : page_or_title =
  let day = journal_day_of_offset offset_days in
  match Ldb.get_journal_page_by_day db day with
  | Some p -> Page_ent p
  | None -> Page_title (string_of_int day)

(* template/target-page — the block's page, or itself when a page *)
let target_page (target : entity) : entity option =
  if Ldb.is_page target then Some target
  else Ldb.ref_ent target "block/page"

(* template/page-ref-for — [[uuid]] when entity, else [[title]] *)
let page_ref_for (p : page_or_title) : string =
  let s =
    match p with
    | Page_ent e -> (
        match Ldb.uuid_value e "block/uuid" with
        | Some u -> u
        | None -> Option.value (Ldb.string_value e "block/title") ~default:"")
    | Page_title t -> t
  in
  Db_content.page_ref s

(* template/dynamic-template-matches — trimmed lowercased <%...%>
   matches *)
let dynamic_template_matches (content : string) : string list =
  if content = "" then []
  else
    let rec loop pos acc =
      match Regexp.exec ~pos template_re content with
      | None -> List.rev acc
      | Some m ->
          let g =
            match m.Regexp.groups.(1) with
            | Some s -> Unicode.lowercase (Unicode.trim s)
            | None -> ""
          in
          loop m.Regexp.last (g :: acc)
    in
    loop 0 []

(* template/block-template-contents — title + raw-title +
   properties-text-values values *)
let block_template_contents (block : Block_map.t) : string list =
  let str_attr a =
    match Block_map.attr_value block a with
    | Some (String s) -> [ s ]
    | _ -> []
  in
  let pvs =
    match Block_map.attr_value block "block/properties-text-values" with
    | Some (Map kvs) ->
        List.filter_map (fun (_k, v) -> match v with String s -> Some s | _ -> None) kvs
    | _ -> []
  in
  str_attr "block/title" @ str_attr "block/raw-title" @ pvs

(* template/dynamic-template-journal-days *)
let dynamic_template_journal_days (blocks : Block_map.t list) : int list =
  blocks
  |> List.concat_map block_template_contents
  |> List.concat_map dynamic_template_matches
  |> List.filter_map journal_offset
  |> List.map journal_day_of_offset
  |> List.sort_uniq Stdlib.compare

let variable_rules (db : db) (target : entity) =
  let time = current_time () in
  let journal_ref offset = page_ref_for (journal_page_or_title db offset) in
  function
  | "time" -> Some time
  | "current page" ->
      (match target_page target with
       | Some page -> Some (page_ref_for (Page_ent page))
       | None -> Some (journal_ref 0))
  | variable -> Option.map journal_ref (journal_offset variable)

let resolve_string (content : string) rules : string =
  Regexp.replace_all template_re
    ~f:(fun ~match_:_ ~groups ~offset:_ ~input:_ ->
      match groups.(1) with
      | Some m ->
          let m' = Unicode.trim m in
          if m' = "" then ""
          else
            let lowered = Unicode.lowercase m' in
            (match rules lowered with
             | Some r -> r
             | None -> m')
      | None -> "")
    content

let resolve_field (v : value) rules : value =
  match v with
  | String s -> String (resolve_string s rules)
  | _ -> v

let resolve_properties_text_values (v : value) rules : value =
  match v with
  | Map kvs ->
      Map (List.map (fun (k, v') -> (k, resolve_field v' rules)) kvs)
  | _ -> v

(* template/resolve-block *)
let resolve_block (block : Block_map.t) rules : Block_map.t =
  let resolve_attr block a f =
    match Block_map.attr_value block a with
    | Some v -> Block_map.put block a (f v rules)
    | None -> block
  in
  let block = resolve_attr block "block/title" resolve_field in
  let block = resolve_attr block "block/raw-title" resolve_field in
  resolve_attr block "block/properties-text-values" resolve_properties_text_values

(* template/normalize-block — cljs (into {} block) + keep :db/id.
   Converts entity-sourced maps to plain maps: (db/id, Ref id) becomes
   (db/id, Int64 id) so insert-blocks' de/entity? check routes them through
   the cljs (merge block m) path that preserves all attrs. *)
let normalize_block (block : Block_map.t) : Block_map.t =
  List.map
    (fun (k, v) ->
      if k = "db/id" then
        match v with Ref id -> (k, Int64 (Int64.of_int id)) | _ -> (k, v)
      else (k, v))
    block

(* template/resolve-dynamic-template-blocks *)
let resolve_dynamic_template_blocks (db : db) (target : entity)
    (blocks : Block_map.t list) : Block_map.t list =
  let rules = variable_rules db target in
  List.map (fun b -> resolve_block (normalize_block b) rules) blocks
