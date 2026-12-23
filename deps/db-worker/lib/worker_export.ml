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
  (* Mixed clipboard selections need page titles as roots above their children,
     just like a page linked into an outline. *)
  let include_pages = Clj_value.truthy (Clj_value.map_get v "include-page-content?") in
  { Export_file.default_tree_opts with
    link = include_pages
  ; init_level =
      (match Sqlite_build.bm_get_opt m "init-level" with
       | Some (Int64 n) -> Datascript.Util.int64_to_int n
       | _ -> if include_pages then Some 1 else None)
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
  |> List.map (fun (title, content, _journal_day) -> (title, content))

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
    else if selection.all_pages && not opts.link then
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
    else if selection.all_pages && not opts.link then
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
      ; Keyword "include-properties?", Bool include_properties
      ; Keyword "include-page-content?", Clj_value.map_get options_v "include-page-content?" ]
  in
  let format_string = function Keyword f | String f -> f | _ -> "markdown" in
  match format_type with
  | Format_markdown ->
      let export_data =
        get_blocks_export_data db root_block_uuids_or_page_uuid opts_v
          content_config_v
      in
      Export_text_impl.export_helper
        ~content:export_data.export_data_content
        ~format:(format_string export_data.export_data_format)
        ~options:options_v
  | Format_opml ->
      let nodes, format_v, title_v =
        get_blocks_export_tree db root_block_uuids_or_page_uuid opts_v
          content_config_v
      in
      let title = match title_v with String s -> s | _ -> "untitled" in
      Export_markup_impl.opml_tree ~nodes
        ~format:(format_string format_v) ~options:options_v ~title
  | Format_html ->
      let nodes, format_v, _title_v =
        get_blocks_export_tree db root_block_uuids_or_page_uuid opts_v
          content_config_v
      in
      Export_markup_impl.html_tree ~nodes
        ~format:(format_string format_v) ~options:options_v


let journal_markdown_path (day : int) : string =
  let year = day / 10000
  and month = (day / 100) mod 100
  and date = day mod 100 in
  Printf.sprintf "journals/%04d_%02d_%02d.md" year month date

(* Keep ordinary-page archive stems inside one path component and outside
   the legacy file-graph namespace syntax. The importer percent-decodes the
   stem only after stripping the raw .md extension and replacing literal dots,
   so these escapes decode back to title characters rather than archive
   structure. *)
let archive_page_filename_stem (title : string) : string =
  let buf = Buffer.create (String.length title) in
  String.iter
    (fun c ->
      match c with
      | '.' -> Buffer.add_string buf "%2E"
      | '/' -> Buffer.add_string buf "%2F"
      | '\\' -> Buffer.add_string buf "%5C"
      | '%' -> Buffer.add_string buf "%25"
      | _ -> Buffer.add_char buf c)
    title;
  Buffer.contents buf

(* Common filesystems cap a single path component at 255 bytes. ZIP entries
   may be longer, but extracting the archive must not fail with
   ENAMETOOLONG, so the complete filename including .md is budgeted in
   UTF-8 bytes. *)
let archive_component_byte_budget = 255

let archive_markdown_extension = ".md"

(* Stable 64-bit hex digest of the full title, reusing the sync checksum
   primitives (FNV+DJB over UTF-16 code units) so distinct titles cannot
   collide in practice when truncation makes their escaped prefixes equal. *)
let archive_title_digest (title : string) : string =
  Db_sync_checksum.checksum_of_state
    (Db_sync_checksum.digest_string
       (Db_sync_checksum.fnv_offset, Db_sync_checksum.djb_offset)
       title)

let high_surrogate u = u >= 0xD800 && u <= 0xDBFF
let low_surrogate u = u >= 0xDC00 && u <= 0xDFFF

let paired_surrogate units idx =
  high_surrogate units.(idx)
  && idx + 1 < Array.length units
  && low_surrogate units.(idx + 1)

(* UTF-8 bytes emitted for the scalar starting at a UTF-16 unit index.
   Platform strings are UTF-8 bytes natively and UTF-16 text under Melange;
   Unicode.utf16_units gives both representations the same scalar boundary
   view. Well-formed worker titles do not contain lone surrogates. *)
let scalar_utf8_len units idx =
  if paired_surrogate units idx then 4
  else
    let u = units.(idx) in
    if u < 0x80 then 1 else if u < 0x800 then 2 else 3

let scalar_unit_width units idx = if paired_surrogate units idx then 2 else 1

let utf8_byte_len (text : string) : int =
  let units = Unicode.utf16_units text in
  let n = Array.length units in
  let rec loop idx len =
    if idx >= n then len
    else
      loop
        (idx + scalar_unit_width units idx)
        (len + scalar_utf8_len units idx)
  in
  loop 0 0

let escaped_utf8_len units idx =
  match units.(idx) with
  | 0x2E (* . *) | 0x2F (* / *) | 0x5C (* \\ *) | 0x25 (* % *) -> 3
  | _ -> scalar_utf8_len units idx

(* Bounded stem for titles whose fully escaped filename would exceed the
   component budget: the longest raw title prefix (truncated at a Unicode
   scalar boundary) whose escaped form leaves room for the "-" digest
   separator, the 16 hex digest characters and the .md extension, escaped
   with the same structural encoding as ordinary stems, plus the digest of
   the complete untruncated title. *)
let bounded_archive_page_filename_stem (title : string) : string =
  let digest = archive_title_digest title in
  let reserved =
    1 + String.length digest + String.length archive_markdown_extension
  in
  let prefix_budget = archive_component_byte_budget - reserved in
  let units = Unicode.utf16_units title in
  let n = Array.length units in
  let rec loop idx escaped_len =
    if idx >= n then n
    else
      let seq_escaped = escaped_utf8_len units idx in
      if escaped_len + seq_escaped > prefix_budget then idx
      else
        loop
          (idx + scalar_unit_width units idx)
          (escaped_len + seq_escaped)
  in
  let prefix_len = loop 0 0 in
  archive_page_filename_stem (Unicode.js_sub title 0 prefix_len) ^ "-" ^ digest

(* Filename stem plus the Markdown content carrier for one ordinary page.
   Stems within the byte budget keep the plain reversible encoding. For
   over-budget titles the stem is a bounded truncated prefix plus a digest
   of the full title, and the full original title is prepended as the
   file-head title property: the legacy importer's get-page-name prefers
   that property over the filename, and the db-graph property import
   already absorbs title instead of surfacing it as a visible property. *)
let archive_page_file ~(title : string) ~(content : string) : string * string =
  let stem = archive_page_filename_stem title in
  if utf8_byte_len stem + String.length archive_markdown_extension
     <= archive_component_byte_budget
  then ("pages/" ^ stem ^ archive_markdown_extension, content)
  else
    ( "pages/" ^ bounded_archive_page_filename_stem title
      ^ archive_markdown_extension
    , "title:: " ^ title ^ "\n\n" ^ content )

let archive_config_files (db : db) : (string * string) list =
  let journal_format = Ldb.journal_title_format db in
  if journal_format = Date_time_util.default_journal_title_formatter then []
  else
    [ ( "logseq/config.edn"
      , Printf.sprintf "{:journal/page-title-format %s}\n"
          (Edn_util.pr_str (String journal_format)) ) ]

(* cljs export-files-as-markdown over every page returned by
   get-all-page->content. The first pass renders each page tree; the
   second pass runs the same markdown export-helper pipeline as master,
   including its final newline/canonical formatting. Journals use the
   file-graph journals/yyyy_MM_dd.md convention so the exported archive
   carries the journal identity that Markdown content itself cannot
   represent. Ordinary pages live under pages/, keeping them distinct from
   journal files even when their visible titles are date-shaped. Structural
   characters in ordinary-page stems are percent-encoded by
   archive_page_filename_stem so legacy filename parsing cannot reinterpret
   them as archive structure. Titles whose escaped filename would exceed
   the 255-byte filesystem component budget use a bounded digest stem and
   carry the full title in the file-head title property instead; see
   archive_page_file. A custom journal title format is carried in
   config.edn because the canonical journal stem intentionally does not
   encode that format. *)
let export_all_markdown_files (db : db) (options_v : value) :
    (string * string) list =
  archive_config_files db
  @ (Export_file.get_all_page_content db ~ctx:(context_of_value options_v)
     |> List.map (fun (title, content, journal_day) ->
         let content =
           Export_text_impl.export_helper ~content
             ~format:"markdown" ~options:Nil
         in
         match journal_day with
         | Some day -> (journal_markdown_path day, content)
         | None ->
           archive_page_file ~title:(Option.value ~default:"" title) ~content))
