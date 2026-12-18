(* Faithful port of src/main/frontend/worker/export.cljs — the worker-layer
   helpers behind the export thread-api endpoints.

   - get_all_page_content: cljs `common-file/get-all-page->content` re-export.
   - get_blocks_export_data: cljs `get-blocks-export-data` (coll-or-single uuid
     args, all-pages / single-page / root-blocks branches).
   - get_debug_datoms: cljs `get-debug-datoms` — datoms with url values and
     sensitive title/name values scrubbed.
   - export_blocks_as_format: cljs `export-blocks-as-format` — ->db-edn via
     Gp_mldoc.to_db_edn, then the handler.export text pipeline
     (Export_common_impl / Export_text_impl) for :markdown, or the structured
     OPML/HTML renderers. Endpoint_export rejects unsupported formats at the
     protocol boundary.

   init() wiring: none — called by Endpoint_export. *)

open Datascript

module BM = Block_map

(* cljs context map keys -> Export_file.context. Callers pass a plain options
   map (e.g. frontend.handler.export.common/get-content-config or
   {:export-bullet-indentation ...}); absent keys keep cljs behavior where
   (or (:export-bullet-indentation context) "  ") and nil flags are false. *)
let context_of_value (v : value) : Export_file.context =
  let m = Sqlite_build.bm_of_value v in
  let s k =
    match Sqlite_build.bm_get_opt m k with
    | Some (String x) -> Some x
    | _ -> None
  in
  let b k =
    match Sqlite_build.bm_get_opt m k with
    | Some (Bool x) -> x
    | _ -> false
  in
  { export_bullet_indentation =
      Option.value ~default:"  " (s "export-bullet-indentation")
  ; excluded_properties =
      (match Sqlite_build.bm_get_opt m "excluded-properties" with
       | Some c ->
           List.filter_map
             (function
               | Keyword x -> Some x
               | String x -> Some x
               | _ -> None)
             (Sqlite_build.coll_items c)
       | None -> [])
  ; export_properties_as_list_items = b "export-properties-as-list-items?"
  ; export_node_property_values_as_page_refs =
      b "export-node-property-values-as-page-refs?"
  ; export_default_property_values_as_blocks =
      b "export-default-property-values-as-blocks?"
  ; preserve_block_refs = b "preserve-block-refs?"
  ; date_formatter = s "date-formatter"
  ; encode_highlight_as_mark = b "encode-highlight-as-mark?" }

(* cljs opts map -> Export_file.tree_opts. cljs block-children-content only
   uses init-level/open-blocks-only?/include-properties? (the latter via
   transform-content's {:or {include-properties? true}}). *)
let tree_opts_of_value (v : value) : Export_file.tree_opts =
  let m = Sqlite_build.bm_of_value v in
  { Export_file.default_tree_opts with
    init_level =
      (match Sqlite_build.bm_get_opt m "init-level" with
       | Some (Int64 n) -> Datascript.Util.int64_to_int n
       | _ -> None)
  ; open_blocks_only =
      (match Sqlite_build.bm_get_opt m "open-blocks-only?" with
       | Some v -> Sqlite_build.truthy v
       | None -> false)
  ; include_properties =
      (match Sqlite_build.bm_get_opt m "include-properties?" with
       (* cljs {:or {include-properties? true}} — nil falls back to true *)
       | Some (Bool false) -> false
       | _ -> true)
  ; heading_to_list =
      (match Sqlite_build.bm_get_opt m "heading-to-list?" with
       | Some v -> Sqlite_build.truthy v
       | None -> false) }

(* cljs get-all-page->content — alias of common-file/get-all-page->content.
   cljs passes options through as the export context map. *)
let get_all_page_content (db : db) (options_v : value) :
    (string option * string) list =
  Export_file.get_all_page_content db ~ctx:(context_of_value options_v)

(* cljs string/trim-newline *)
let trim_newline (s : string) : string =
  let n = String.length s in
  let is_ws c = c = '\n' || c = '\r' in
  let i0 = ref 0 in
  while !i0 < n && is_ws s.[!i0] do
    incr i0
  done;
  let i1 = ref n in
  while !i1 > !i0 && is_ws s.[!i1 - 1] do
    decr i1
  done;
  String.sub s !i0 (!i1 - !i0)

let uuid_of_v = function
  | Uuid u -> Some u
  | String u -> Some u
  | _ -> None

type export_format =
  | Format_markdown
  | Format_opml
  | Format_html

let export_format_of_value = function
  | Keyword "markdown" | String "markdown" -> Some Format_markdown
  | Keyword "opml" | String "opml" -> Some Format_opml
  | Keyword "html" | String "html" -> Some Format_html
  | _ -> None

type blocks_export_data =
  { export_data_content : string
  ; export_data_format : value
  ; export_data_title : value
  }

type export_selection =
  { root_block_uuids : value list
  ; blocks : entity option list
  ; all_pages : bool
  ; single_page : bool
  ; format : value
  ; title : value
  }

let resolve_export_selection db (root_block_uuids_or_page_uuid : value)
    : export_selection =
  let root_block_uuids =
    match root_block_uuids_or_page_uuid with
    | Vector vs | List vs | Set vs -> vs
    | _ -> [ root_block_uuids_or_page_uuid ]
  in
  (* cljs (mapv #(d/entity db [:block/uuid %]) root-block-uuids) —
     unresolvable uuids stay in the vector as nil. *)
  let blocks : entity option list =
    List.map
      (fun v ->
        match uuid_of_v v with
        | Some u -> Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))
        | None -> None)
      root_block_uuids
  in
  (* cljs (every? ldb/page? blocks) — nil entity => not a page; empty => true *)
  let all_pages =
    List.for_all (function Some e -> Ldb.is_page e | None -> false) blocks
  in
  let single_page = List.length blocks = 1 && all_pages in
  let first_block =
    match List.nth_opt blocks 0 with Some e -> e | None -> None
  in
  let format =
    match first_block with
    | Some e -> Option.value ~default:(Keyword "markdown") (Ldb.value e "block/format")
    | None -> Keyword "markdown"
  in
  let title =
    match root_block_uuids_or_page_uuid, first_block with
    | Uuid _, Some e -> Option.value ~default:Nil (Ldb.value e "block/title")
    | _, Some e when single_page -> Option.value ~default:Nil (Ldb.value e "block/title")
    | _ -> String "untitled"
  in
  { root_block_uuids; blocks; all_pages; single_page; format; title }

(* cljs get-blocks-export-data *)
let get_blocks_export_data (db : db) (root_block_uuids_or_page_uuid : value)
    (opts_v : value) (content_config_v : value) : blocks_export_data =
  let ctx = context_of_value content_config_v in
  let opts = tree_opts_of_value opts_v in
  let selection = resolve_export_selection db root_block_uuids_or_page_uuid in
  let content =
    if selection.single_page then (
      (* single-page => export a page, including the page's title and properties *)
      match List.nth_opt selection.root_block_uuids 0 with
      | Some v -> (
          match uuid_of_v v with
          | Some u -> Export_file.block_to_content db ~block_uuid:u ~opts ~ctx
          | None -> "")
      | None -> "")
    else if selection.all_pages then
      (* all pages => just send page titles; cljs (str nil) => "" in the join *)
      String.concat "\n"
        (List.map
           (fun (e : entity option) ->
             match e with
             | Some e -> Option.value ~default:"" (Ldb.string_value e "block/title")
             | None -> "")
           selection.blocks)
    else
      (* multiple root blocks => just the content of all the blocks *)
      List.map
        (fun v ->
          match uuid_of_v v with
          | Some u -> trim_newline (Export_file.block_to_content db ~block_uuid:u ~opts ~ctx)
          | None -> "")
        selection.root_block_uuids
      |> String.concat "\n"
  in
  { export_data_content = content
  ; export_data_format = selection.format
  ; export_data_title = selection.title }

(* Structured export selection for OPML/HTML. Unlike get-blocks-export-data,
   this preserves the database parent/child relation instead of serializing it
   as markdown indentation. *)
let get_blocks_export_tree db (root_block_uuids_or_page_uuid : value)
    (opts_v : value) (content_config_v : value)
    : Export_file.export_node list * value * value =
  let ctx = context_of_value content_config_v in
  let opts = tree_opts_of_value opts_v in
  let selection = resolve_export_selection db root_block_uuids_or_page_uuid in
  let nodes =
    if selection.single_page then
      match uuid_of_v (List.hd selection.root_block_uuids) with
      | Some u -> Export_file.structured_tree db ~block_uuid:u ~opts ~ctx
      | None -> []
    else if selection.all_pages then
      List.filter_map
        (fun (e : entity option) ->
          match e with
          | Some e ->
              Option.map
                (fun export_content ->
                   { Export_file.export_content; export_children = [] })
                (Ldb.string_value e "block/title")
          | None -> None)
        selection.blocks
    else
      List.concat_map
        (fun v ->
          match uuid_of_v v with
          | Some u -> Export_file.structured_tree db ~block_uuid:u ~opts ~ctx
          | None -> [])
        selection.root_block_uuids
  in
  (nodes, selection.format, selection.title)

(* common-util/url? — protocol://-style (js/URL origin check) *)
let url_re = Regexp.compile "[a-zA-Z][a-zA-Z0-9+\\-.]*://"
let url_p (s : string) : bool = Regexp.test url_re s

(* cljs get-debug-datoms — returns the kept datoms with scrubbed values *)
let get_debug_datoms (conn : conn) : datom list =
  let db = Datascript.db conn in
  datoms db Eavt ()
  |> List.of_seq
  |> List.map (fun (d : datom) ->
       if
         d.a = "block/title"
         && (match d.v with String s -> url_p s | _ -> false)
       then { d with v = String "https://logseq.com/debug" }
       else if
         (d.a = "block/title" || d.a = "block/name")
         &&
         (* scrub unless entity is an ident, journal page, built-in page,
            or created-from :logseq.property/query — a missing entity
            still scrubs (cljs every check is true on nil) *)
         match Ldb.ent_of_id db d.e with
         | Some e ->
             Ldb.ident_of e = None
             && not (Ldb.is_journal e)
             && not (Ldb.built_in e)
             && (match
                    Ldb.ref_ent e "logseq.property/created-from-property"
                  with
                  | Some p -> Ldb.ident_of p <> Some "logseq.property/query"
                  | None -> true)
         | None -> true
       then (
         match d.v with
         | String s ->
             (* cljs (count v) — UTF-16 code units *)
             { d with
               v =
                 String
                   ("debug "
                    ^ string_of_int d.e
                    ^ " "
                    ^ String.make (Unicode.js_length s) 'x') }
         | _ -> d)
       else d)

(* Convert a structured export tree to the flat mldoc-shaped AST consumed by
   the existing reference/embed pipeline. Hierarchy comes from export_node;
   markdown parsing is limited to each block's own content. *)
let content_to_ast ~(content : string) : Export_common_impl.block_ast list =
  if Unicode.trim content = "" then []
  else
    Gp_mldoc.to_db_edn ~content ~format:"markdown"
    |> Clj_value.coll_items
    |> List.map (Export_common_impl.normalize_property_drawer ~content)
    |> List.filter (fun a -> not (Export_common_impl.properties_block_ast a))

let heading_ast level title =
  let content =
    Map
      [ Keyword "level", Int64 (Int64.of_int level)
      ; Keyword "title", title
      ; Keyword "unordered", Bool true ]
  in
  { Export_common_impl.node = Vector [ String "Heading"; content ]
  ; meta = Export_common_impl.no_meta }

let rec export_node_to_ast level (node : Export_file.export_node)
    : Export_common_impl.block_ast list =
  let parsed = content_to_ast ~content:node.export_content in
  let primary, rest =
    match parsed with
    | first :: rest when Export_common_impl.ast_type first.node = "Paragraph" ->
        (heading_ast level (Export_common_impl.ast_content first.node), rest)
    | first :: rest when Export_common_impl.ast_type first.node = "Heading" ->
        let _, c = Export_common_impl.pair_of first in
        let c = Export_common_impl.assoc_v c "level" (Int64 (Int64.of_int level)) in
        let c = Export_common_impl.assoc_v c "unordered" (Bool true) in
        ({ first with node = Vector [ String "Heading"; c ] }, rest)
    | _ -> (heading_ast level (Vector []), parsed)
  in
  let rest =
    List.map
      (fun part ->
         if fst (Export_common_impl.pair_of part) = "Heading" then
           Export_common_impl.flatten_content_heading part
         else part)
      rest
  in
  primary :: rest
  @ List.concat_map
      (fun child -> export_node_to_ast (level + 1) child)
      node.export_children

let export_nodes_to_ast nodes =
  List.concat_map (export_node_to_ast 1) nodes

(* cljs block-ast — single block rendered at init-level 1. *)
let block_ast_resolver db ~(ctx : Export_file.context) ~open_blocks_only
    ~include_properties (block_uuid : string) : Export_common_impl.block_ast list =
  let opts =
    { Export_file.default_tree_opts with
      init_level = Some 1
    ; open_blocks_only
    ; include_properties }
  in
  Export_file.structured_tree db ~block_uuid ~opts ~ctx
  |> export_nodes_to_ast

(* cljs block-children-content — follows :block/link, renders the whole
   subtree (open-blocks-only drops collapsed descendants). *)
let block_children_ast_resolver db ~(ctx : Export_file.context) ~open_blocks_only
    ~include_properties (block_uuid : string) : Export_common_impl.block_ast list =
  match List.nth_opt (Ldb.get_block_and_children db block_uuid) 0 with
  | None -> []
  | Some block ->
      let link = Ldb.ref_ent block "block/link" in
      let root = match link with Some l -> l | None -> block in
      (match Ldb.value root "block/uuid" with
       | Some (Uuid u) ->
           let opts =
             { Export_file.default_tree_opts with
               init_level = Some 1
             ; link = link <> None
             ; open_blocks_only
             ; include_properties }
           in
           Export_file.structured_tree db ~block_uuid:u ~opts ~ctx
           |> export_nodes_to_ast
       | _ -> [])

(* cljs page-ast — page's children content. *)
let page_ast_resolver db ~(ctx : Export_file.context) ~open_blocks_only
    ~include_properties (page_name : string) : Export_common_impl.block_ast list =
  match Ldb.get_page db (String page_name) with
  | None -> []
  | Some page ->
      (match Ldb.value page "block/uuid" with
       | Some (Uuid u) ->
           let opts =
             { Export_file.default_tree_opts with open_blocks_only; include_properties }
           in
           Export_file.structured_tree db ~block_uuid:u ~opts ~ctx
           |> export_nodes_to_ast
       | _ -> [])

(* Resolver bundle shared by single-block and whole-graph markdown export. *)
let export_resolvers db ~(ctx : Export_file.context) ~open_blocks_only
    ~include_properties : Export_common_impl.resolvers =
  { block_ast = block_ast_resolver db ~ctx ~open_blocks_only ~include_properties
  ; block_children_ast =
      block_children_ast_resolver db ~ctx ~open_blocks_only ~include_properties
  ; page_ast = page_ast_resolver db ~ctx ~open_blocks_only ~include_properties }

(* cljs export-blocks-as-format — markdown plus the structured OPML/HTML
   renderers. Structured formats use the database tree directly; only each
   block's own content is parsed as markup. *)
let export_blocks_as_format (db : db) (root_block_uuids_or_page_uuid : value)
    (format_type : export_format) (options_v : value) (content_config_v : value)
    : string =
  let remove_options =
    List.filter_map
      (function Keyword k -> Some k | String k -> Some k | _ -> None)
      (Clj_value.coll_items (Clj_value.map_get options_v "remove-options"))
  in
  let include_properties = not (List.mem "property" remove_options) in
  let open_blocks_only =
    Clj_value.truthy
      (Clj_value.get_in options_v [ "other-options"; "open-blocks-only" ])
  in
  let opts_v =
    Map
      [ Keyword "open-blocks-only?", Bool open_blocks_only
      ; Keyword "include-properties?", Bool include_properties ]
  in
  let ctx = context_of_value content_config_v in
  let resolvers =
    export_resolvers db ~ctx ~open_blocks_only ~include_properties
  in
  let format_string = function Keyword f | String f -> f | _ -> "markdown" in
  match format_type with
  | Format_markdown ->
      let export_data =
        get_blocks_export_data db root_block_uuids_or_page_uuid opts_v
          content_config_v
      in
      Export_text_impl.export_helper ~resolvers
        ~content:export_data.export_data_content
        ~format:(format_string export_data.export_data_format)
        ~options:options_v
  | Format_opml ->
      let nodes, format_v, title_v =
        get_blocks_export_tree db root_block_uuids_or_page_uuid opts_v
          content_config_v
      in
      let title = match title_v with String s -> s | _ -> "untitled" in
      Export_markup_impl.opml_tree ~resolvers ~nodes
        ~format:(format_string format_v) ~options:options_v ~title
  | Format_html ->
      let nodes, format_v, _title_v =
        get_blocks_export_tree db root_block_uuids_or_page_uuid opts_v
          content_config_v
      in
      Export_markup_impl.html_tree ~resolvers ~nodes
        ~format:(format_string format_v) ~options:options_v


(* cljs export-files-as-markdown over every page returned by
   get-all-page->content. The first pass renders each page tree; the
   second pass runs the same markdown export-helper pipeline as master,
   including its final newline/canonical formatting. *)
let export_all_markdown_files (db : db) (options_v : value) :
    (string * string) list =
  let ctx = context_of_value options_v in
  let resolvers =
    export_resolvers db ~ctx ~open_blocks_only:false ~include_properties:true
  in
  get_all_page_content db options_v
  |> List.map (fun (title, content) ->
      let title = Option.value ~default:"" title in
      ( title ^ ".md"
      , Export_text_impl.export_helper ~resolvers ~content
          ~format:"markdown" ~options:Nil ))
