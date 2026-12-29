(* logseq.common.export.file — render page/block trees to markdown file
   content. Shared by the markdown mirror and the export endpoints. *)

open Datascript

(* Render context shared by one export run (cljs `context` map). *)
type context =
  { export_bullet_indentation : string
  ; excluded_properties : attr list
  ; export_properties_as_list_items : bool
  ; export_node_property_values_as_page_refs : bool
  ; export_default_property_values_as_blocks : bool
  ; preserve_block_refs : bool
  ; asset_base_url : string option
  ; date_formatter : string option
  ; encode_highlight_as_mark : bool }

(* cljs block->content-context used by the markdown mirror. *)
let mirror_context =
  { export_bullet_indentation = "  "
  ; excluded_properties = []
  ; export_properties_as_list_items = true
  ; export_node_property_values_as_page_refs = true
  ; export_default_property_values_as_blocks = true
  ; preserve_block_refs = true
  ; asset_base_url = None
  ; date_formatter = None
  ; encode_highlight_as_mark = false }

type tree_opts =
  { init_level : int option
  ; link : bool
  ; include_page_properties : bool
  ; open_blocks_only : bool
  ; heading_to_list : bool
  ; include_properties : bool
  ; include_fenced_tags : bool
  ; max_level : int option
    (* Markdown "Max depth": outline blocks below this level are left out.
       Long-form paragraphs are flat text, so they always stay. *)
  }

let default_tree_opts =
  { init_level = None
  ; link = false
  ; include_page_properties = false
  ; open_blocks_only = false
  ; heading_to_list = false
  ; include_properties = true
  ; include_fenced_tags = true
  ; max_level = None }

(* Logical export tree used by structured formats. Markdown export remains a
   serialization of this tree, but OPML/HTML must not recover the tree by
   reparsing indentation from that serialization. *)
type export_node =
  { export_content : string
  ; export_children : export_node list }


let split_lines s = if s = "" then [] else String.split_on_char '\n' s

let decorate_file_format_content db (block : entity) (content : string) : string =
  let status = Markdown_file_format.task_status_marker db block in
  let tag_tokens = Markdown_file_format.tag_tokens block in
  let newline = String.index_opt content '\n' in
  let first_end = Option.value newline ~default:(String.length content) in
  let first = String.sub content 0 first_end in
  (* A task's marker is separate from its title. Status-only blocks can
     already contain the marker as part of the rendered content. *)
  let literal_title =
    match status with
    | Some marker when Markdown_file_format.content_has_status_marker first marker ->
        Markdown_file_format.task_object db block
    | _ -> false
  in
  let decorated =
    Markdown_file_format.decorate_block_content ~literal_title ~status ~tag_tokens (Some first)
  in
  match newline with
  | None -> decorated
  | Some newline ->
      let suffix_len = String.length content - newline in
      let decorated_len = String.length decorated in
      let output = Bytes.create (decorated_len + suffix_len) in
      Bytes.blit_string decorated 0 output 0 decorated_len;
      Bytes.blit_string content newline output decorated_len suffix_len;
      Bytes.unsafe_to_string output

(* ---------- db-property predicates ---------- *)

let logseq_property_namespaces =
  [ "logseq.property"; "logseq.property.tldraw"; "logseq.property.pdf";
    "logseq.property.fsrs"; "logseq.property.linked-references";
    "logseq.property.asset"; "logseq.property.table"; "logseq.property.node";
    "logseq.property.code"; "logseq.property.repeat"; "logseq.property.journal";
    "logseq.property.class"; "logseq.property.view"; "logseq.property.user";
    "logseq.property.history"; "logseq.property.reaction";
    "logseq.property.sync"; "logseq.property.publish"; "logseq.property.recycle";
    "logseq.property.comments"; "logseq.property.agent" ]

(* db-property/property? — user-visible property idents. *)
let is_property_attr (a : attr) : bool =
  match String.index_opt a '/' with
  | Some i ->
      let ns = String.sub a 0 i in
      List.mem ns logseq_property_namespaces
      || Ns_util.str_contains ns ".property"
      || List.mem a Plain_value.public_db_attribute_properties
  | None -> List.mem a Plain_value.public_db_attribute_properties

(* db-property/db-attribute-properties *)
let db_attribute_properties =
  [ "block/alias"; "block/tags"; "block/parent"; "block/order";
    "block/collapsed?"; "block/page"; "block/refs"; "block/link"; "block/title";
    "block/closed-value-property"; "block/journal-day"; "block/created-at";
    "block/updated-at" ]

(* db-property/properties — entity's user-visible property pairs. *)
let properties (e : entity) : (attr * tx_value) list =
  Datascript.entity_attrs e |> List.filter (fun (a, _) -> is_property_attr a)

let is_many (tv : tx_value) : bool =
  match tv with Many_values _ | Many_entities _ -> true | _ -> false

(* tx_value -> plain values; entity refs resolve through the db. *)
let tx_values db (tv : tx_value) : value list =
  let ref_of (te : tx_entity) =
    match te.db_id with
    | Some (Entity_id id) -> Some (Ref id)
    | Some r -> Option.map (fun (e : entity) -> Ref e.id) (Datascript.entity db r)
    | None -> None
  in
  match tv with
  | One_value v -> [ v ]
  | Many_values vs -> vs
  | One_entity te -> Option.to_list (ref_of te)
  | Many_entities tes -> List.filter_map ref_of tes

(* db-property/sort-properties — by :block/order then :block/uuid;
   nil order sorts last. *)
let sort_properties (props : entity list) : entity list =
  let uuid_of e =
    match Ldb.value e "block/uuid" with Some (Uuid u) -> u | _ -> ""
  in
  List.stable_sort
    (fun a b ->
       match Ldb.value a "block/order", Ldb.value b "block/order" with
       | None, None -> compare (uuid_of a) (uuid_of b)
       | None, Some _ -> 1
       | Some _, None -> -1
       | Some x, Some y ->
           (match compare x y with 0 -> compare (uuid_of a) (uuid_of b) | c -> c))
    props

let ent_of_value db (v : value) : entity option =
  match v with Ref id -> Ldb.ent_of_id db id | _ -> None

(* ---------- value rendering ---------- *)

let string_of_value (v : value) : string =
  match v with
  | Int64 n -> Int64.to_string n
  | Float f -> Common_util.js_string_of_float f
  | String s -> s
  | Bool b -> string_of_bool b
  | Keyword k -> k
  | Symbol s -> s
  | Uuid u -> u
  | Instant ms -> Int64.to_string ms
  | Ref id -> string_of_int id
  | _ -> ""

(* journal title for a yyyymmdd int using the context formatter. *)
let journal_day_title day (ctx : context) : string =
  Ldb.journal_title_of_day day
    (Option.value ctx.date_formatter ~default:"MMM do, yyyy")

let datetime_value_to_string (v : value) (ctx : context) : string option =
  match v with
  | Int64 n when n >= 10000101L && n <= 99991231L ->
      Some (journal_day_title (Int64.to_int n) ctx)
  | Int64 n when n >= 100000000000L ->
      let y, m, d, h, mi, _, _ =
        Time.civil_fields
          (Time.civil_of_epoch_ms (Time.local_tz ()) (Time.epoch_ms n))
      in
      let day = (y * 10000) + (m * 100) + d in
      Some (Printf.sprintf "%s %02d:%02d" (journal_day_title day ctx) h mi)
  | Instant n when n >= 100000000000L ->
      let y, m, d, h, mi, _, _ =
        Time.civil_fields
          (Time.civil_of_epoch_ms (Time.local_tz ()) (Time.epoch_ms n))
      in
      let day = (y * 10000) + (m * 100) + d in
      Some (Printf.sprintf "%s %02d:%02d" (journal_day_title day ctx) h mi)
  | _ -> None

(* cljs entity-content: :block/title or :logseq.property/value. *)
let entity_content (e : entity) : string option =
  match Ldb.string_value e "block/title" with
  | Some _ as s -> s
  | None ->
      (match Ldb.value e "logseq.property/value" with
       | Some (String s) -> Some s
       | Some v -> Some (string_of_value v)
       | None -> None)

let property_type (property : entity) : string option =
  match Ldb.value property "logseq.property/type" with
  | Some (Keyword k) -> Some k
  | Some (String s) -> Some s
  | _ -> None

let rec property_value_to_string db (property : entity) (v : value) (ctx : context)
    : string option =
  let node_ref content =
    if ctx.export_node_property_values_as_page_refs
       && property_type property = Some "node" && Unicode.trim content <> ""
    then "[[" ^ content ^ "]]"
    else content
  in
  let values_string vs =
    List.filter_map
      (fun v -> property_value_to_string db property v ctx)
      vs
    |> String.concat ", "
  in
  match v with
  | Ref id ->
      (match Ldb.ent_of_id db id with
       | Some e ->
           (match entity_content e with
            | Some c -> Some (node_ref c)
            | None -> Some (node_ref ""))
       | None -> Some "")
  | Keyword k -> Some k
  | Int64 _ | Float _ | Instant _ ->
      if property_type property = Some "datetime" then
        (match datetime_value_to_string v ctx with
         | Some s -> Some s
         | None -> Some (string_of_value v))
      else Some (string_of_value v)
  | Set vs | Vector vs | List vs -> Some (values_string vs)
  | String s -> Some s
  | Bool b -> Some (string_of_bool b)
  | Symbol s -> Some s
  | Uuid s -> Some s
  | Nil -> None
  | _ -> Some (string_of_value v)

(* sort key: entities with :block/order first by order, rest by rendered
   value (cljs property-value-sort-key). *)
let property_value_sort_key db property v ctx =
  match ent_of_value db v with
  | Some e ->
      (match Ldb.value e "block/order" with
       | Some (String s) -> (0, s)
       | _ -> (1, Option.value (property_value_to_string db property v ctx) ~default:""))
  | None -> (1, Option.value (property_value_to_string db property v ctx) ~default:"")

let property_values_seq db property (tv : tx_value) (ctx : context) : value list =
  let vs = tx_values db tv in
  if is_many tv then
    List.stable_sort
      (fun a b ->
         compare
           (property_value_sort_key db property a ctx)
           (property_value_sort_key db property b ctx))
      vs
  else vs

let property_line_content property_title (value : string option) spaces
    (ctx : context) : string =
  spaces
  ^ (if ctx.export_properties_as_list_items then "* " else "")
  ^ property_title ^ "::"
  ^ (match value with Some v -> " " ^ v | None -> "")

let default_property_values_as_blocks property (tv : tx_value) (ctx : context) : bool =
  ctx.export_default_property_values_as_blocks
  && property_type property = Some "default"
  && not
       (List.exists
          (fun v ->
             match ent_of_value property.db v with
             | Some e -> Option.is_some (Ldb.value e "block/closed-value-property")
             | None -> false)
          (tx_values property.db tv))

(* ---------- mutually recursive renderers ---------- *)

let repeated_export_indent (ctx : context) count =
  let b' = Buffer.create 16 in
  for _ = 1 to max 0 count do
    Buffer.add_string b' ctx.export_bullet_indentation
  done;
  Buffer.contents b'

let fenced_tags_content (block : entity) level (ctx : context) : string option =
  if Markdown_file_format.fenced_file_format_block block then
    match Markdown_file_format.tag_titles block with
    | [] -> None
    | titles ->
        let spaces_tabs =
          if level = 0 then ""
          else repeated_export_indent ctx (level - 1) ^ "  "
        in
        Some
          (property_line_content "tags"
             (Some
                (String.concat ", "
                   (List.map (fun title -> "[[" ^ title ^ "]]") titles)))
             spaces_tabs ctx)
  else None

let visible_sorted_properties db (block : entity) (ctx : context)
    : (attr * tx_value) list * entity list =
  let props =
    properties block
    |> List.filter (fun (a, _) -> not (List.mem a db_attribute_properties))
    |> List.filter (fun (a, _) -> not (List.mem a ctx.excluded_properties))
    |> List.filter (fun (a, _) ->
           match Datascript.entity db (Ident a) with
           | Some pe -> not (Ldb.truthy (Ldb.value pe "logseq.property/hide?"))
           | None -> true)
  in
  let sorted =
    List.filter_map (fun (a, _) -> Datascript.entity db (Ident a)) props
    |> sort_properties
  in
  (props, sorted)

let empty_placeholder_value db (v : value) : bool =
  match v with
  | Keyword "logseq.property/empty-placeholder" -> true
  | Ref id ->
      (match Ldb.ent_of_id db id with
       | Some e -> Ldb.ident_of e = Some "logseq.property/empty-placeholder"
       | None -> false)
  | _ -> false

let rec block_properties_content db ~ancestors (block : entity) level ~(opts : tree_opts)
    (ctx : context) : string option =
  let props, sorted = visible_sorted_properties db block ctx in
  let status_is_encoded = Markdown_file_format.task_status_marker db block <> None in
  let status_is_empty_placeholder =
    match List.assoc_opt "logseq.property/status" props with
    | Some tv ->
        (match tx_values db tv with
         | [] -> false
         | vs -> List.for_all (empty_placeholder_value db) vs)
    | None -> false
  in
  let props, sorted =
    if status_is_encoded || status_is_empty_placeholder then
      ( List.filter (fun (a, _) -> a <> "logseq.property/status") props
      , List.filter
          (fun property ->
             match Ldb.value property "db/ident" with
             | Some (Keyword "logseq.property/status") -> false
             | _ -> true)
          sorted )
    else (props, sorted)
  in
  let spaces_tabs =
    if level = 0 then ""
    else repeated_export_indent ctx (level - 1) ^ "  "
  in
  let value_level =
    level + (if ctx.export_properties_as_list_items then 2 else 1)
  in
  let lines =
    List.filter_map
      (fun (property : entity) ->
         match Ldb.value property "db/ident" with
         | Some (Keyword ident) ->
             (match List.assoc_opt ident props with
              | Some tv ->
                  let property_title =
                    match Ldb.string_value property "block/title" with
                    | Some t -> t
                    | None ->
                        (match Ldb.string_value property "block/raw-title" with
                         | Some t -> t
                         | None -> ident)
                  in
                  if default_property_values_as_blocks property tv ctx then
                    Some
                      (property_line_content property_title None spaces_tabs ctx
                       ^ "\n"
                       ^ property_value_blocks_content db ~ancestors property tv
                           value_level ~opts ctx)
                  else
                    let value =
                      match tx_values db tv with
                      | [ v ] -> property_value_to_string db property v ctx
                      | vs ->
                          Some
                            (List.filter_map
                               (fun v -> property_value_to_string db property v ctx)
                               vs
                             |> String.concat ", ")
                    in
                    Some
                      (property_line_content property_title value spaces_tabs ctx)
              | None -> None)
         | _ -> None)
      sorted
  in
  (match lines with [] -> None | _ -> Some (String.concat "\n" lines))

(* property-value-block-title — value entity's title through
   recur-replace-uuid (preserving block refs when context asks). *)
and property_value_block_title db property (v : value) (ctx : context)
    : string option =
  match ent_of_value db v with
  | Some e ->
      Db_content.recur_replace_uuid_in_block_title ~max_depth:10
        ~replace_block_refs:(not ctx.preserve_block_refs) e
  | None -> property_value_to_string db property v ctx

and default_property_value_block_content db ~ancestors property (v : value) level
    ~(opts : tree_opts) (ctx : context) : string =
  let spaces_tabs = repeated_export_indent ctx (level - 1) in
  let line =
    spaces_tabs ^ "- "
    ^ Option.value (property_value_block_title db property v ctx) ~default:""
  in
  match ent_of_value db v with
  | Some value_e when Db_reference.IdSet.mem value_e.id ancestors -> line
  | Some value_e ->
      let ancestors = Db_reference.IdSet.add value_e.id ancestors in
      let props = block_properties_content db ~ancestors value_e level ~opts ctx in
      let children = property_value_children_content db ~ancestors value_e level ~opts ctx in
      String.concat ""
        (List.filter_map Fun.id
           [ Some line;
             Option.map (fun c -> "\n" ^ c) props;
             Option.map (fun c -> "\n" ^ c) children ])
  | None -> line

and property_value_blocks_content db ~ancestors property (tv : tx_value) level
    ~(opts : tree_opts) (ctx : context) : string =
  property_values_seq db property tv ctx
  |> List.map (fun v ->
         default_property_value_block_content db ~ancestors property v level ~opts ctx)
  |> String.concat "\n"

(* property-value-children-content — value entity's own children rendered
   one level deeper. *)
and property_value_children_content db ~ancestors (value_e : entity) level
    ~(opts : tree_opts) (ctx : context) : string option =
  if opts.open_blocks_only && Ldb.truthy (Ldb.value value_e "block/collapsed?") then None
  else
    match Ldb.sort_by_order (Ldb.parent_children value_e) with
    | [] -> None
    | children ->
        let child_opts =
          { opts with
            init_level = Some (level + 1)
          ; link = false
          ; include_page_properties = false }
        in
        let contents =
          List.concat_map
            (fun child -> node_to_lines db child (level + 1) ~opts:child_opts ~ctx ~ancestors)
            children
        in
        (match contents with [] -> None | _ -> Some (String.concat "\n" contents))

(* property-value-block-content — "property:: value" line for blocks
   created from a property value. *)
and property_value_block_content db (b : entity) (ctx : context) : string option =
  match Ldb.ref_ent b "logseq.property/created-from-property" with
  | Some property ->
      let property_title =
        match Ldb.string_value property "block/title" with
        | Some t -> Some t
        | None ->
            (match Ldb.string_value property "block/raw-title" with
             | Some t -> Some t
             | None ->
                 (match Ldb.value property "db/ident" with
                  | Some (Keyword k) -> Some k
                  | _ -> None))
      in
      (match property_title with
       | Some title ->
           let value =
             match Ldb.string_value b "block/title" with
             | Some _ as s -> s
             | None ->
                 (match Ldb.value b "logseq.property/value" with
                  | Some v -> property_value_to_string db property v ctx
                  | None -> None)
           in
           Some (property_line_content title value "" ctx)
       | None -> None)
  | None -> None

and markdown_link_label (title : string) : string =
  title
  |> fun s -> Common_util.str_replace_all s "\\" "\\\\"
  |> fun s -> Common_util.str_replace_all s "]" "\\]"
  |> fun s -> Common_util.str_replace_all s "\r\n" " "
  |> fun s -> Common_util.str_replace_all s "\n" " "
  |> Unicode.trim

and markdown_link_url (url : string) : string =
  url
  |> fun s -> Common_util.str_replace_all s " " "%20"
  |> fun s -> Common_util.str_replace_all s "(" "%28"
  |> fun s -> Common_util.str_replace_all s ")" "%29"

and image_asset_type (asset_type : value option) : bool =
  let ext =
    match asset_type with
    | Some (Keyword s) | Some (String s) -> String.lowercase_ascii s
    | _ -> ""
  in
  ext <> ""
  && List.mem ext
       [ "gif"; "svg"; "jpeg"; "ico"; "png"; "jpg"; "bmp"; "webp";
         "avif"; "cr2"; "jxl" ]

and asset_export_href (b : entity) (ctx : context) : string option =
  let external_url =
    match Ldb.value b "logseq.property.asset/external-url" with
    | Some (String s) when Unicode.trim s <> "" -> Some s
    | _ -> None
  in
  match external_url with
  | Some _ as url -> url
  | None ->
      let ext =
        match Ldb.value b "logseq.property.asset/type" with
        | Some (Keyword s) | Some (String s) when Unicode.trim s <> "" -> Some s
        | _ -> None
      in
      (match ext, Ldb.value b "block/uuid" with
       | Some ext, Some (Uuid uuid) ->
           let base = Option.value ctx.asset_base_url ~default:("../" ^ Common_config.local_assets_dir) in
           Some (base ^ "/" ^ uuid ^ "." ^ ext)
       | _ -> None)

(* cljs asset-export-title: image assets keep their hidden file metadata out
   of the property export, so the block title must carry the image reference. *)
and asset_export_title (b : entity) (title : string) (ctx : context) : string option =
  if Ldb.asset b && image_asset_type (Ldb.value b "logseq.property.asset/type") then
    match asset_export_href b ctx with
    | Some href ->
        Some
          ("![" ^ markdown_link_label title ^ "](" ^ markdown_link_url href ^ ")")
    | None -> None
  else None

and block_title_content db (b : entity) (ctx : context) : string option =
  match property_value_block_content db b ctx with
  | Some s -> Some s
  | None ->
      let title =
        Db_content.recur_replace_uuid_in_block_title ~max_depth:10
          ~replace_block_refs:(not ctx.preserve_block_refs) b
      in
      (match title with
       | Some title ->
           (match asset_export_title b title ctx with
            | Some _ as asset_title -> asset_title
            | None -> Some title)
       | None ->
           (match asset_export_title b "" ctx with
            | Some _ as asset_title -> asset_title
            | None -> None))

(* ---------- formatting ---------- *)

and indented_block_content content spaces =
  let len = String.length content in
  let newline_count = ref 0 in
  for i = 0 to len - 1 do
    if content.[i] = '\n' then incr newline_count
  done;
  if !newline_count = 0 || spaces = "" then content
  else begin
    let spaces_len = String.length spaces in
    let output = Bytes.create (len + (!newline_count * spaces_len)) in
    let out_pos = ref 0 in
    for i = 0 to len - 1 do
      let c = content.[i] in
      Bytes.set output !out_pos c;
      incr out_pos;
      if c = '\n' then begin
        Bytes.blit_string spaces 0 output !out_pos spaces_len;
        out_pos := !out_pos + spaces_len
      end
    done;
    Bytes.unsafe_to_string output
  end

and bounded_heading_level (heading : value option) level =
  match heading with
  | Some (Int64 n) -> Datascript.Util.int64_to_int n |> Option.map (fun n -> max 1 (min 6 n))
  | Some (Bool true) -> Some (min (level + 1) 6)
  | _ -> None

and strip_heading_prefix (content : string) : string =
  let s = Unicode.trim content in
  let n = String.length s in
  let i = ref 0 in
  while !i < n && s.[!i] = '#' do
    incr i
  done;
  let j = ref !i in
  while !j < n && (s.[!j] = ' ' || s.[!j] = '\t') do
    incr j
  done;
  if !i = 0 then s else String.sub s !j (n - !j)

and quote_content (content : string) : string =
  match split_lines content with
  | [] -> ">"
  | lines ->
      String.concat "\n"
        (List.map (fun l -> if Unicode.trim l = "" then ">" else "> " ^ l) lines)

and code_fence (content : string) : string =
  let max_run = ref 0 in
  let run = ref 0 in
  String.iter
    (fun c ->
       if c = '`' then begin
         incr run;
         if !run > !max_run then max_run := !run
       end
       else run := 0)
    content;
  String.make (max 3 (!max_run + 1)) '`'

and format_markdown_block_content (b : entity) content level heading_to_list
    : string =
  let kw_string v = match v with Some (Keyword k) -> Some k | _ -> None in
  match kw_string (Ldb.value b "logseq.property.node/display-type") with
  | Some "quote" -> quote_content content
  | Some "code" ->
      let lang =
        match Ldb.value b "logseq.property.code/lang" with
        | Some (String s) -> s
        | _ -> ""
      in
      let fence = code_fence content in
      fence
      ^ (if Unicode.trim lang <> "" then lang else "")
      ^ "\n" ^ content ^ "\n" ^ fence
  | Some "math" -> "$$\n" ^ content ^ "\n$$"
  | _ ->
      (match bounded_heading_level (Ldb.value b "logseq.property/heading") level with
       | Some hl when not heading_to_list ->
           String.make hl '#' ^ " " ^ strip_heading_prefix content
       | _ -> content)

and highlighted_block (b : entity) : bool =
  Option.is_some (Ldb.value b "logseq.property/background-color")

and export_heading_level heading heading_to_list level =
  if heading_to_list then
    match heading with
    | Some (Int64 n) -> (
        match Datascript.Util.int64_to_int n with
        | Some n -> if n > 1 then n - 1 else n
        | None -> level)
    | _ -> level
  else level

and logical_block_content db (b : entity) level ~(opts : tree_opts) (ctx : context)
    : string =
  let heading_to_list = opts.heading_to_list in
  let heading = Ldb.value b "logseq.property/heading" in
  let content = Option.value (block_title_content db b ctx) ~default:"" in
  let content =
    if ctx.encode_highlight_as_mark
       && (match Ldb.value b "logseq.property.node/display-type" with
           | Some (Keyword ("code" | "math")) -> false
           | _ -> true)
       && Unicode.trim content <> ""
       && highlighted_block b
    then "^^" ^ content ^ "^^"
    else content
  in
  let level = export_heading_level heading heading_to_list level in
  if heading_to_list then strip_heading_prefix content
  else format_markdown_block_content b content level heading_to_list

and transform_content db ~ancestors (b : entity) level ~(opts : tree_opts) (ctx : context)
    : string =
  let original_level = level in
  let level =
    export_heading_level
      (Ldb.value b "logseq.property/heading")
      opts.heading_to_list level
  in
  let spaces =
    let b' = Buffer.create 16 in
    for _ = 1 to max 0 (level - 1) do
      Buffer.add_string b' ctx.export_bullet_indentation
    done;
    Buffer.contents b'
  in
  let prefix = spaces ^ "-" in
  let property_spaces = spaces ^ "  " in
  let content = logical_block_content db b original_level ~opts ctx in
  let content = decorate_file_format_content db b content in
  let new_content = indented_block_content (Unicode.trim content) property_spaces in
  let sep = if Unicode.trim new_content = "" then "" else " " in
  let content = prefix ^ sep ^ new_content in
  let props =
    if opts.include_properties then block_properties_content db ~ancestors b level ~opts ctx
    else None
  in
  let fenced_tags =
    if opts.include_fenced_tags then fenced_tags_content b level ctx else None
  in
  let metadata =
    String.concat "\n" (List.filter_map Fun.id [ props; fenced_tags ])
  in
  if metadata = "" then content else content ^ "\n" ^ metadata

(* ---------- tree render ---------- *)

and node_children ~open_blocks_only (e : entity) : entity list =
  if open_blocks_only && Ldb.truthy (Ldb.value e "block/collapsed?") then []
  else Ldb.sort_by_order (Ldb.parent_children e)

(* cljs page? in tree->file-content: node has no :block/page. *)
and is_page_node (e : entity) : bool = Option.is_none (Ldb.value e "block/page")

(* A DB embed displays the linked entity at the host's level. Only its
   ancestors can form a cycle, so siblings may export the same subtree. *)
and export_occurrence (host : entity) (opts : tree_opts) ancestors =
  let children = node_children ~open_blocks_only:opts.open_blocks_only in
  let e, opts = match Ldb.ref_ent host "block/link" with
    | Some target -> target, { opts with link = true }
    | None -> host, opts in
  let repeated = Db_reference.IdSet.mem e.id ancestors in
  let opts = if repeated then { opts with include_properties = false } else opts in
  let target_children = if repeated then [] else children e in
  (* Existing hosts can carry children of their own. Keep them even when
     the linked target has already appeared on this path. *)
  let descendants =
    if host.id = e.id || Db_reference.IdSet.mem host.id ancestors then target_children
    else target_children @ children host in
  let ancestors = Db_reference.IdSet.add host.id (Db_reference.IdSet.add e.id ancestors) in
  e, opts, descendants, ancestors

(* Long-form prose exports as plain paragraphs: no dash, no indent, no
   properties, and a blank line before each paragraph, so Markdown readers
   and word processors see ordinary paragraphs. Long-form applies to a
   block marked long-form, everything under it, and every block of a page
   marked long-form. *)
and is_long_form (e : entity) = Ldb.value e "logseq.property/long-form?" = Some (Bool true)

and inside_long_form (e : entity) =
  let rec up depth e =
    depth < 256
    && (match Ldb.ref_ent e "block/parent" with
        | Some parent -> is_long_form parent || up (depth + 1) parent
        | None -> false)
  in
  up 0 e

and prose_paragraph db (e : entity) level ~(opts : tree_opts) (ctx : context) =
  "\n" ^ Unicode.trim (logical_block_content db e level ~opts ctx)

and node_to_lines ?(prose = false) db host level ~(opts : tree_opts) ~(ctx : context) ~ancestors
    : string list =
  let e, opts, children, ancestors = export_occurrence host opts ancestors in
  let page = is_page_node e in
  let prose = prose || is_long_form e in
  match opts.max_level with
  | Some n when level > n && not (prose || page) -> []
  | _ ->
  let content =
    if prose && not page then Some (prose_paragraph db e level ~opts ctx)
    else if page && not opts.link && opts.include_page_properties then
      (if opts.include_properties then block_properties_content db ~ancestors e 0 ~opts ctx
       else None)
    else if page && not opts.link then None
    else
      Some
        (transform_content db ~ancestors e level ~opts ctx)
  in
  (* cljs recurses with (dissoc opts :link :include-page-properties?)
     plus {:init-level (inc level)}; include-properties? therefore carries
     into descendants. open_blocks_only stays: the OCaml walk prunes
     collapsed subtrees lazily, where cljs pre-filters the pulled tree once
     via remove-collapsed-descendants. *)
  let child_opts =
    { init_level = Some (level + 1)
    ; link = false
    ; include_page_properties = false
    ; open_blocks_only = opts.open_blocks_only
    ; heading_to_list = false
    ; include_properties = opts.include_properties
    ; include_fenced_tags = opts.include_fenced_tags
    ; max_level = opts.max_level
    }
  in
  (match content with Some c -> [ c ] | None -> [])
  @ List.concat_map
      (fun c ->
         node_to_lines ~prose db c (level + 1) ~opts:child_opts ~ctx ~ancestors)
      children

and tree_to_file_content db (root : entity) ~(opts : tree_opts) ~(ctx : context)
    : string =
  let level = Option.value opts.init_level ~default:1 in
  (* Max depth counts from the first exported row: a page's own row is not
     exported, so its children are depth 1 whatever level they print at. *)
  let opts =
    let first_row = if is_page_node root && not opts.link then level + 1 else level in
    { opts with max_level = Option.map (fun n -> n + first_row - 1) opts.max_level }
  in
  (* cljs (remove nil?) — keeps "" and whitespace lines *)
  let lines =
    node_to_lines ~prose:(inside_long_form root) db root level ~opts ~ctx
      ~ancestors:Db_reference.IdSet.empty
  in
  (* A long-form paragraph carries its separating blank line in front;
     the first one has nothing to separate from. *)
  let lines = match lines with
    | first :: rest when String.length first > 0 && first.[0] = '\n' ->
        String.sub first 1 (String.length first - 1) :: rest
    | lines -> lines
  in
  String.concat "\n" lines

(* block->content — entity's subtree rendered as markdown. *)
and block_to_content db ~block_uuid ~(opts : tree_opts) ~(ctx : context) : string =
  match Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
  | None -> ""
  | Some root ->
      let init_level =
        match opts.init_level with
        | Some l -> l
        | None -> if Ldb.is_page root then 0 else 1
      in
      tree_to_file_content db root
        ~opts:{ opts with init_level = Some init_level } ~ctx

(* Structured export trees keep the database parent/child relation intact.
   Only the content of each individual block is markdown; no outliner nesting
   is recovered from bullet indentation. *)
let rec structured_node db host level ~(opts : tree_opts) ~(ctx : context) ~ancestors : export_node =
  let e, opts, children, ancestors = export_occurrence host opts ancestors in
  let page = is_page_node e in
  let export_content, property_children =
    if page && not opts.link then
      if opts.include_page_properties && opts.include_properties then
        let property_lines, property_children =
          structured_property_lines_and_children db e 0 ~opts ~ctx
            ~ancestors
        in
        (String.concat "\n" property_lines, property_children)
      else ("", [])
    else structured_block_content_and_properties db ~ancestors e level ~opts ~ctx
  in
  let child_opts =
    { init_level = Some (level + 1)
    ; link = false
    ; include_page_properties = false
    ; open_blocks_only = opts.open_blocks_only
    ; heading_to_list = false
    ; include_properties = opts.include_properties
    ; include_fenced_tags = opts.include_fenced_tags
    ; max_level = opts.max_level
    }
  in
  { export_content
  ; export_children =
      property_children
      @ List.map
          (fun child ->
             structured_node db child (level + 1) ~opts:child_opts ~ctx ~ancestors)
          children }

(* Property values and linked subtrees share one path through the graph. *)
and structured_property_value_node db property (v : value) level
    ~(opts : tree_opts) ~(ctx : context)
    ~ancestors : export_node =
  let fallback =
    Option.value (property_value_block_title db property v ctx) ~default:""
  in
  match ent_of_value db v with
  | Some value_e when not (Db_reference.IdSet.mem value_e.id ancestors) ->
      let ancestors = Db_reference.IdSet.add value_e.id ancestors in
      let property_lines, nested_property_children =
        structured_property_lines_and_children db value_e level ~opts ~ctx
          ~ancestors
      in
      let export_content =
        match property_lines with
        | [] -> fallback
        | _ ->
            let props = String.concat "\n" property_lines in
            if fallback = "" then props else fallback ^ "\n" ^ props
      in
      let child_opts =
        { init_level = Some (level + 1)
        ; link = false
        ; include_page_properties = false
        ; open_blocks_only = opts.open_blocks_only
        ; heading_to_list = false
        ; include_properties = opts.include_properties
        ; include_fenced_tags = opts.include_fenced_tags
        ; max_level = opts.max_level
        }
      in
      let children =
        node_children ~open_blocks_only:opts.open_blocks_only value_e
        |> List.map (fun child ->
               structured_node db child (level + 1) ~opts:child_opts ~ctx
                 ~ancestors)
      in
      { export_content
      ; export_children = nested_property_children @ children }
  | _ -> { export_content = fallback; export_children = [] }

and structured_block_content_and_properties db ~ancestors (b : entity) level
    ~(opts : tree_opts) ~(ctx : context) : string * export_node list =
  let content = Unicode.trim (logical_block_content db b level ~opts ctx) in
  let property_lines, property_children =
    structured_property_lines_and_children db b level ~opts ~ctx
      ~ancestors
  in
  match property_lines with
  | [] -> (content, property_children)
  | _ ->
      let props = String.concat "\n" property_lines in
      ( (if content = "" then props else content ^ "\n" ^ props)
      , property_children )

and structured_property_lines_and_children db (b : entity) level
    ~(opts : tree_opts) ~(ctx : context)
    ~ancestors : string list * export_node list =
  if not opts.include_properties then ([], [])
  else
    let props, sorted = visible_sorted_properties db b ctx in
    if props = [] then ([], [])
    else
      let lines_rev = ref [] and children_rev = ref [] in
      List.iter
        (fun (property : entity) ->
          match Ldb.value property "db/ident" with
          | Some (Keyword ident) -> (
              match List.assoc_opt ident props with
              | Some tv ->
                  let property_title =
                    match Ldb.string_value property "block/title" with
                    | Some t -> t
                    | None ->
                        (match Ldb.string_value property "block/raw-title" with
                         | Some t -> t
                         | None -> ident)
                  in
                  if default_property_values_as_blocks property tv ctx then begin
                    lines_rev :=
                      property_line_content property_title None "" ctx :: !lines_rev;
                    property_values_seq db property tv ctx
                    |> List.iter (fun v ->
                           let node =
                             structured_property_value_node db property v
                               (level + 1) ~opts ~ctx ~ancestors
                           in
                           children_rev := node :: !children_rev)
                  end
                  else
                    let value =
                      match tx_values db tv with
                      | [ v ] -> property_value_to_string db property v ctx
                      | vs ->
                          Some
                            (List.filter_map
                               (fun v -> property_value_to_string db property v ctx)
                               vs
                             |> String.concat ", ")
                    in
                    lines_rev :=
                      property_line_content property_title value "" ctx :: !lines_rev
              | None -> ())
          | _ -> ())
        sorted;
      (List.rev !lines_rev, List.rev !children_rev)

let structured_tree db ~block_uuid ~(opts : tree_opts) ~(ctx : context)
    : export_node list =
  match Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
  | None -> []
  | Some root ->
      let init_level =
        match opts.init_level with
        | Some l -> l
        | None -> if Ldb.is_page root then 0 else 1
      in
      let node =
        structured_node db root init_level
          ~opts:{ opts with init_level = Some init_level } ~ctx
          ~ancestors:Db_reference.IdSet.empty
      in
      if is_page_node root && not opts.link && node.export_content = "" then
        node.export_children
      else [ node ]

(* get-all-page->content — export every page as (title, content, journal
   day). The journal day lets whole-graph Markdown export preserve journal
   identity in the file path; Markdown content itself has no journal marker. *)
let get_all_page_content db ~(ctx : context) :
    (string option * string * int option) list =
  let built_in_pages = [ "Library"; "Quick add"; "Contents" ] in
  Datascript.datoms db Datascript.Avet ~a:"block/name" ()
  |> Seq.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
  |> List.of_seq
  |> List.filter (fun ent ->
         (not (Ldb.built_in ent))
         || List.mem
              (Option.value (Ldb.string_value ent "block/title") ~default:"")
              built_in_pages)
  (* cljs keeps [nil content] entries for pages lacking title/uuid *)
  |> List.map (fun (e : entity) ->
         let title =
           match Ldb.value e "block/title" with
           | Some (String s) -> Some s
           | _ -> None
         in
         let content =
           match Ldb.value e "block/uuid" with
           | Some (Uuid u) ->
               block_to_content db ~block_uuid:u ~opts:default_tree_opts
                 ~ctx
           | _ -> ""
         in
         let journal_day =
           if Ldb.is_journal e then
             match Ldb.value e "block/journal-day" with
             | Some (Int64 day) -> Datascript.Util.int64_to_int day
             | _ -> None
           else None
         in
         (title, content, journal_day))
