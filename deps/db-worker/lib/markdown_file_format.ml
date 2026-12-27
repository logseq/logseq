(* Serialization of DB-backed task and tag objects into file-format Markdown.
   Only marker spellings that the file importer can map back to equivalent
   status semantics are emitted inline; other statuses remain properties. *)

open Datascript

let ref_or_tag_re = Regexp.compile "(#?)\\[\\[([^\\[\\]]+)\\]\\]"

let simple_hashtag_re =
  Regexp.compile ~caseless:true "(^|\\s)#([^\\s#\\[\\]\\(\\),.;:'\"`]+)"

let simple_tag_token_re = Regexp.compile "[^\\s#\\[\\]\\(\\),.;:'\"`]+"

let group m i =
  if i < Array.length m.Regexp.groups then m.Regexp.groups.(i) else None

let group_str m i = Option.value ~default:"" (group m i)

let find_all_groups re s : Regexp.re_match list =
  let rec loop pos acc =
    match Regexp.exec ~pos re s with
    | None -> List.rev acc
    | Some m ->
        let next = if m.Regexp.last <= pos then pos + 1 else m.Regexp.last in
        loop next (m :: acc)
  in
  loop 0 []

type ref_target = { title : string; tag : bool }

let content_ref_targets (title : string) : ref_target list =
  let page_ref_targets =
    find_all_groups ref_or_tag_re title
    |> List.filter_map (fun m ->
           let page_title = group_str m 2 in
           if not (Ldb.is_uuid_string page_title) then
             Some { title = page_title; tag = group_str m 1 = "#" }
           else None)
  in
  let tag_targets =
    find_all_groups simple_hashtag_re title
    |> List.filter_map (fun m ->
           let t = group_str m 2 in
           if not (Ldb.is_uuid_string t) then Some { title = t; tag = true }
           else None)
  in
  let seen = Hashtbl.create 8 in
  List.filter
    (fun (r : ref_target) ->
       if Hashtbl.mem seen (r.title, r.tag) then false
       else begin
         Hashtbl.add seen (r.title, r.tag) ();
         true
       end)
    (page_ref_targets @ tag_targets)

let importer_custom_status_markers = [ "WAIT"; "WAITING"; "IN-PROGRESS" ]

(* Custom choices round-trip through the importer only when their stored text
   is already one of its exact marker spellings. Normalizing mixed-case or
   whitespace-containing choice text would reimport as a different choice. *)
let exact_custom_status_marker (content : string) : string option =
  if List.mem content importer_custom_status_markers then Some content else None

let built_in_status_marker (ident : string) : string option =
  match ident with
  | "logseq.property/status.todo" -> Some "TODO"
  | "logseq.property/status.doing" -> Some "DOING"
  | "logseq.property/status.done" -> Some "DONE"
  | "logseq.property/status.canceled" -> Some "CANCELED"
  | _ -> None

let status_marker db (v : value) : string option =
  match v with
  | Keyword k ->
      (match built_in_status_marker k with
       | Some _ as marker -> marker
       | None -> exact_custom_status_marker k)
  | Ref id ->
      (match Ldb.ent_of_id db id with
       | Some status ->
           (match Option.bind (Ldb.ident_of status) built_in_status_marker with
            | Some _ as marker -> marker
            | None ->
                (match Ldb.string_value status "block/title" with
                 | Some c -> exact_custom_status_marker c
                 | None ->
                     (match Ldb.value status "logseq.property/value" with
                      | Some (String c) -> exact_custom_status_marker c
                      | Some (Int64 n) -> exact_custom_status_marker (Int64.to_string n)
                      | _ -> None)))
       | None -> None)
  | _ -> None

let task_object db (block : entity) : bool =
  match Datascript.entity db (Ident "logseq.class/Task") with
  | Some task -> Db_class.class_instance task block
  | None -> Ldb.has_tag block "logseq.class/Task"

(* A task without an explicit status datom has the Status property default in
   entity-plus semantics. An explicit empty placeholder remains markerless. *)
let task_status_marker db (block : entity) : string option =
  let has_status_datoms =
    Datascript.datoms db Datascript.Eavt ~e:block.id
      ~a:"logseq.property/status" ()
    |> Seq.take 1 |> List.of_seq
    |> fun l -> l <> []
  in
  if not (task_object db block || has_status_datoms) then None
  else
    let status_value =
      match Ldb.value block "logseq.property/status" with
      | Some _ as v -> v
      | None ->
          (match Datascript.entity db (Ident "logseq.property/status") with
           | Some prop ->
               (match Ldb.value prop "logseq.property/default-value" with
                | Some (Keyword k) ->
                    Option.map
                      (fun (e : entity) -> Ref e.id)
                      (Datascript.entity db (Ident k))
                | v -> v)
           | None -> None)
    in
    Option.bind status_value (status_marker db)

let simple_tag_token title =
  match Regexp.exec ~pos:0 simple_tag_token_re title with
  | Some m -> m.Regexp.offset = 0 && m.last = String.length title
  | None -> false

let token_title token =
  if
    String.length token >= 5
    && String.sub token 0 3 = "#[["
    && String.sub token (String.length token - 2) 2 = "]]"
  then String.sub token 3 (String.length token - 5)
  else if String.length token >= 1 && token.[0] = '#' then
    String.sub token 1 (String.length token - 1)
  else token

let tag_title (tag : entity) : string option =
  match Ldb.string_value tag "block/title" with
  | Some t when Unicode.trim t <> "" -> Some t
  | Some _ -> None
  | None ->
      (match Ldb.string_value tag "block/name" with
       | Some t when Unicode.trim t <> "" -> Some t
       | _ -> None)

let built_in_tag (tag : entity) : bool =
  Ldb.built_in tag
  ||
  match Ldb.value tag "db/ident" with
  | Some (Keyword k) ->
      (match String.index_opt k '/' with
       | Some i -> String.sub k 0 i = "logseq.class"
       | None -> false)
  | _ -> false

let tag_titles (block : entity) : string list =
  Ldb.ref_ents block "block/tags"
  |> List.filter (fun t -> not (built_in_tag t))
  |> List.filter_map tag_title
  |> List.sort compare

let fenced_file_format_block (block : entity) : bool =
  match Ldb.value block "logseq.property.node/display-type" with
  | Some (Keyword ("code" | "math")) -> true
  | _ -> false

let tag_token_for_title title =
  if simple_tag_token title then "#" ^ title else "#[[" ^ title ^ "]]"

(* Inline hashtags belong to the textual first line. Code and math nodes
   serialize that line as fence syntax, so their tags use a block property
   instead of corrupting the fence. *)
let tag_tokens (block : entity) : string list =
  if fenced_file_format_block block then []
  else List.map tag_token_for_title (tag_titles block)

let content_has_status_marker content marker =
  content = marker
  || (String.length content > String.length marker
      && String.sub content 0 (String.length marker + 1) = marker ^ " ")

let content_tag_titles content : (string, unit) Hashtbl.t =
  let titles = Hashtbl.create 8 in
  content_ref_targets content
  |> List.iter (fun r ->
         if r.tag then Hashtbl.replace titles (Unicode.lowercase r.title) ());
  titles

let str_blank s = Unicode.trim s = ""

let decorate_block_content ?(literal_title = false) ~status ~tag_tokens content : string =
  let content = Option.value ~default:"" content in
  let content =
    match status with
    | Some m when literal_title || not (content_has_status_marker content m) ->
        if str_blank content then m else m ^ " " ^ content
    | _ -> content
  in
  let existing = content_tag_titles content in
  let tokens' =
    List.filter
      (fun token ->
         not (Hashtbl.mem existing (Unicode.lowercase (token_title token))))
      tag_tokens
  in
  match tokens' with
  | [] -> content
  | _ -> content ^ " " ^ String.concat " " tokens'
