(* Wire encoding for thread-api/apply-outliner-ops plus the post-op page
   refresh: re-invoke get-page-blocks-tree, sync the collapsed set from the
   raw wire (Decode drops block/collapsed?), and republish the page via
   Runtime.send (Page_loaded ...). *)

open Promise_ext
module S = Editor_state

let context_current (context : Model.t) =
  let model = Runtime.model () in
  model.Model.repo = context.Model.repo
  && model.route = context.route
  && model.context_revision = context.context_revision

type refresh_owner =
  { entry : Runtime.reload_origin
  ; mutable cursor : Runtime.reload_origin option
  ; mutable published : bool
  ; mutable outcome : Runtime.reload_result option
  }

let refresh_owner entry =
  { entry; cursor = Some entry; published = false; outcome = None }

let refresh_owner_for = function
  | Some owner -> Some owner
  | None -> Option.map refresh_owner (Runtime.capture_reload_origin ())

let refresh_current ?owner context =
  match owner with
  | None -> context_current context
  | Some owner -> (
      match owner.cursor with
      | Some cursor when Runtime.reload_origin_current cursor -> true
      | _ -> owner.cursor <- None; false)

let send_refresh ?owner action =
  match owner with
  | None -> Runtime.send action
  | Some owner -> (
      match owner.cursor with
      | Some cursor when Runtime.reload_origin_current cursor ->
          owner.cursor <-
            Option.bind (Runtime.send_with_publication action)
              (Runtime.advance_publication cursor);
          if Option.is_some owner.cursor then owner.published <- true
      | _ -> owner.cursor <- None)

let owned_refresh_result owner =
  match owner.outcome with
  | Some (Runtime.Reload_failed _ as result) -> result
  | Some result ->
      if Runtime.reload_result_current result then result
      else Runtime.Reload_superseded
  | None -> (
      match owner.cursor with
      | Some cursor when Runtime.reload_origin_current cursor ->
          if owner.published then
            Runtime.Reload_published
              { publication_origin = owner.entry
              ; publication_generation = cursor.reload_generation
              ; publication_revision = cursor.reload_revision }
          else if cursor = owner.entry then Runtime.Reload_unchanged cursor
          else Runtime.Reload_superseded
      | _ -> Runtime.Reload_superseded)

let owned_refresh_cursor entry result =
  if not (Runtime.reload_result_current result) then None else
  match result with
  | Runtime.Reload_published publication
    when publication.publication_origin = entry ->
      Some { entry with
        reload_generation = publication.publication_generation
      ; reload_revision = publication.publication_revision }
  | Runtime.Reload_unchanged cursor when cursor = entry -> Some cursor
  | _ -> None

exception Owned_refresh_failed of Runtime.reload_result

let require_refresh_success owner =
  match owned_refresh_result owner with
  | Runtime.Reload_failed _ as result ->
      Js.Promise.reject (Owned_refresh_failed result)
  | _ -> Js.Promise.resolve ()

let kw k v = (Wire.Keyword k, v)
let str k v = (Wire.String k, v)

(* cljs page-name-sanity-lc, cheap half: boundary slashes off + lowercase.
   The worker recomputes the full sanity on save (outliner_core page_
   branch), so this only needs to be close enough to key the insert. *)
let page_name_sanity_lc (s : string) : string =
  let s = String.trim s in
  let n = String.length s in
  let i = ref 0 in
  while !i < n && String.unsafe_get s !i = '/' do
    incr i
  done;
  let j = ref (n - 1) in
  while !j >= !i && String.unsafe_get s !j = '/' do
    decr j
  done;
  (if !j >= !i then String.sub s !i (!j - !i + 1) else "")
  |> String.lowercase_ascii

(* parsed title kvs — the (name, uuid) pairs the parse mints prime the
   render pull caches so a remounted [[uuid]] anchor paints its title
   immediately instead of waiting on a worker pull *)
let title_kvs t =
  let kvs, metas = Block_parse.title_fields t in
  Render_inline.prime_ref_metas metas;
  List.map (fun (k, v) -> (Wire.String k, v)) kvs

let page_fields title =
  [ Wire.String "block/tags", Wire.Set [ Wire.Keyword "logseq.class/Page" ]
  ; Wire.String "block/name", Wire.String (page_name_sanity_lc title) ]

(* ~page:true page-ifies the new block (cljs outliner-insert-block!
   library branch): tags #{logseq.class/Page} + block/name; the worker's
   insert tx then dissocs block/page so the block lives only under
   block/parent. ?link carries a [:block/link db-id] embed edge. *)
let block_map ?title ?(page = false) ?link uuid =
  (* cljs wrap-parse-block saves (string/trim title); trim at the single
     constructor so every insert path matches *)
  let title = Option.map String.trim title in
  Wire.Map
    ([ str "block/uuid" (Wire.Uuid uuid) ]
    @ (match title with
      | Some t -> title_kvs t
      | None -> [])
    @
    (if page then page_fields (Option.value title ~default:"") else [])
    @ match link with
      | Some db_id -> [ str "block/link" (Wire.Int db_id) ]
      | None -> [])


(* op entries are [:name [args]] — the args live in a nested seq; the
   worker's op_of_entry only accepts that shape (outliner_op.ml) *)
let op name args = Wire.Array [ Wire.Keyword name; Wire.Array args ]

let uuids_list uuids = Wire.List (List.map (fun u -> Wire.Uuid u) uuids)

(* Name a compound command for semantic replay. Unnamed user batches
   still have one history boundary. *)
let op_opts name = Wire.Map [ kw "outliner-op" (Wire.Keyword name) ]

(* cljs apply-outliner-ops generates a fresh :ui/perf-id per call; the
   worker requires it before emitting the :db-worker/outliner-op-perf
   console line that e2e counts per op *)
let perf_id () = Wire.Uuid (Ui_services.env_random_uuid ())

(* cljs wrap-parse-block: a leading "#"+ whitespace normalizes into
   logseq.property/heading and is stripped from block/title (skipped for
   code/math display types) *)
let markdown_heading_level s =
  let t = String.trim s in
  let n = String.length t in
  let rec hashes i = if i < n && t.[i] = '#' then hashes (i + 1) else i in
  let i = hashes 0 in
  if i >= 1 && i <= 6 && i < n
     && (t.[i] = ' ' || t.[i] = '\t' || t.[i] = '\n')
  then Some i
  else None

let heading_bounds s lvl =
  let rec start i =
    if i < String.length s
       && List.mem s.[i] [ ' '; '\t'; '\n'; '\r'; '\012' ]
    then start (i + 1)
    else i
  in
  let i = start 0 in
  i, i + lvl + 1

let strip_markdown_heading s lvl =
  let i, after = heading_bounds s lvl in
  String.sub s 0 i ^ String.sub s after (String.length s - after)

let is_source_block = S.is_source_block

let source_block uuid = Option.fold ~none:false ~some:is_source_block (S.find uuid)

let code_block uuid =
  match S.find uuid with
  | Some block -> block.Model.block_display_type = Some "code"
  | None -> false

(* Prose is trimmed at editing boundaries, never during autosave. *)
let trim_title uuid title = if source_block uuid then title else String.trim title

let trim_char = function
  | ' ' | '\t' | '\r' | '\n' | '\012' -> true
  | _ -> false

(* A stored blank first line must remain reachable with Backspace. *)
let leading_break_at title i =
  i < String.length title &&
  (title.[i] = '\n' || (title.[i] = '\r' && i + 1 < String.length title && title.[i + 1] = '\n'))

(* Map a caret in the pre-commit edit buffer onto the title that remains
   after trimming and converting a Markdown heading to a property. *)
let caret_after_title_trim uuid title caret =
  if source_block uuid then caret
  else begin
    let len = String.length title in
    if caret < 0 || caret > len then invalid_arg "caret_after_title_trim";
    let rec first i = if i < len && trim_char title.[i] then first (i + 1) else i in
    let first = match markdown_heading_level title with
      | Some level ->
          let _, after = heading_bounds title level in
          if leading_break_at title after then after else first after
      | None -> first 0 in
    if first = len then 0
    else begin
      let rec last i = if trim_char title.[i] then last (i - 1) else i in
      let content_end = last (len - 1) + 1 in
      if caret <= first then 0
      else if caret >= content_end then content_end - first
      else caret - first
    end
  end

(* Explicit saves and newer input supersede preparation only within the
   same origin repo. Navigation retires UI actions, not committed text. *)
let autosave_revisions : (string option * string, int) Hashtbl.t = Hashtbl.create 4
let autosave_revision = ref 0
let save_waiters : (string, (unit -> unit) list) Hashtbl.t = Hashtbl.create 4
let active_saves : (string, int) Hashtbl.t = Hashtbl.create 4
let submitted_saves : (string option, unit Js.Promise.t) Hashtbl.t = Hashtbl.create 4

let pending_autosave_revision uuid =
  Hashtbl.find_opt autosave_revisions ((Runtime.model ()).Model.repo, uuid)

let saves_in_flight repo =
  Option.value (Hashtbl.find_opt active_saves repo) ~default:0 > 0
  || Hashtbl.fold (fun (source, _) _ pending -> pending || source = Some repo)
       autosave_revisions false

let notify_saves = function
  | Some repo when not (saves_in_flight repo) ->
      let callbacks = Option.value (Hashtbl.find_opt save_waiters repo) ~default:[] in
      Hashtbl.remove save_waiters repo;
      List.iter (fun finish -> finish ()) (List.rev callbacks)
  | _ -> ()

let after_saves repo finish =
  if not (saves_in_flight repo) then finish ()
  else Hashtbl.replace save_waiters repo
      (finish :: Option.value (Hashtbl.find_opt save_waiters repo) ~default:[])

let await_saves repo =
  Js.Promise.make (fun ~resolve ~reject:_ ->
    after_saves repo (fun () -> resolve Wire.Nil [@u]))
  |> Js.Promise.then_ (fun _ -> Js.Promise.resolve ())

let begin_save = function
  | None -> ()
  | Some repo -> Hashtbl.replace active_saves repo
      (1 + Option.value (Hashtbl.find_opt active_saves repo) ~default:0)

let finish_save repo =
  (match repo with
   | None -> ()
   | Some repo ->
       let count = Hashtbl.find active_saves repo - 1 in
       if count = 0 then Hashtbl.remove active_saves repo
       else Hashtbl.replace active_saves repo count);
  notify_saves repo

let invalidate_autosave uuid =
  let repo = (Runtime.model ()).Model.repo in
  Hashtbl.remove autosave_revisions (repo, uuid);
  notify_saves repo

exception Worker_load_error of Wire.t

let check_loader_result value =
  if Rtc_error.is_error value then raise (Worker_load_error value)

(* A displayed page name may belong to both a journal and an ordinary
   page. Block references stay UUIDs in the editor, so their titles must
   never compete with named pages. *)
let stored_page_refs origin_repo uuid =
  let has_links title = Str_util.contains title "[[" in
  let pages = Hashtbl.create 8 in
  if Option.exists (fun block -> has_links block.Model.block_title) (S.find uuid)
     || Option.exists (fun (e : S.editing) -> e.uuid = uuid && has_links e.base) (S.editing ())
  then begin
    let* source = Runtime.invoke3 "thread-api/pull" (Wire.String origin_repo)
      (Wire.String "[{:block/refs [:block/uuid :block/title :block/name]}]")
      (Title_refs.uuid_lookup uuid) in
    check_loader_result source;
    (* Only an unambiguous exact label identifies the saved page. The
       order of the ref set must not decide which target receives a tag. *)
    Option.iter (fun refs -> List.iter (fun node ->
      match Wire.map_get_string node "block/name", Wire.map_get_string node "block/title" with
      | Some key, Some title when String.trim key <> "" ->
          Hashtbl.replace pages title (if Hashtbl.mem pages title then None else Some node)
      | _ -> ()) (Wire.elems refs)) (Wire.get source "block/refs");
    Js.Promise.resolve pages
  end else Js.Promise.resolve pages

let saved_page_ref refs name = Option.join (Hashtbl.find_opt refs name)

let lookup_page_reference ~origin_repo uuid name =
  let* known = if Wire.is_uuid_string name then Js.Promise.resolve None
    else
      let* refs = stored_page_refs origin_repo uuid in
      Js.Promise.resolve (saved_page_ref refs name) in
  match known with
  | Some target -> Js.Promise.resolve target
  | None -> Sdk_util.get_by_id_for_repo origin_repo (Wire.page_ref name)

(* cljs wrap-parse-block on save: markdown headings normalize into
   logseq.property/heading, and [[page]]/#tag references resolve into
   block/refs + block/tags with the stored title rewritten to
   [[uuid]] id-ref form — async since Title_refs resolves entities.
   Sync text-only parsing must never run here: a #tag ref emitted as a
   bare {name,title,fresh-uuid} map upserts nothing, minting a partial
   duplicate entity that fails tx validation *)
let block_map_parsed_source ?(page = false) ~origin_repo ~source uuid title =
  if source then
    Js.Promise.resolve
      (* An explicit empty ref set marks source as parsed; omitted refs
         ask the worker to extract page references from the title. *)
      (Wire.Map
         [ str "block/uuid" (Wire.Uuid uuid)
         ; str "block/title" (Wire.String title)
         ; str "block/refs" (Wire.List []) ])
  else
  let title, heading =
    match markdown_heading_level title with
    | Some lvl ->
        (strip_markdown_heading title lvl, Some lvl)
    | _ -> (title, None)
  in
  (* Reuse the stored UUID on later edits. Exact-title lookup by itself
     would change a journal reference into a same-title ordinary page. *)
  let refs = lazy (stored_page_refs origin_repo uuid) in
  let resolve_page name =
    if Wire.is_uuid_string name then Sdk_util.get_entity_for_repo origin_repo name
    else
      let* refs = Lazy.force refs in
      match Option.bind (saved_page_ref refs name) (fun page -> Wire.map_get_uuid page "block/uuid") with
      | Some id ->
          let* page = Sdk_util.get_by_id_for_repo origin_repo (Wire.Uuid id) in
          check_loader_result page;
          if Wire.map_get_uuid page "block/uuid" <> Some id then
            invalid_arg "Stored page reference disappeared during save";
          Js.Promise.resolve page
      | None -> Sdk_util.get_entity_for_repo origin_repo name in
  let* p = Title_refs.parse ~origin_repo ~resolve_page title in
  Js.Promise.resolve
    (Wire.Map
       ([ str "block/uuid" (Wire.Uuid uuid)
        ; str "block/title" (Wire.String p.Title_refs.title) ]
       @ (match heading with
          | Some lvl -> [ str "logseq.property/heading" (Wire.Int lvl) ]
          | None -> [])
       @ Title_refs.kvs_of_parsed p
       @
       if page then page_fields p.Title_refs.title else []))

let block_map_parsed ?page uuid title =
  let origin_repo = Runtime.repo () in
  invalidate_autosave uuid;
  block_map_parsed_source ?page ~origin_repo ~source:(source_block uuid) uuid title

(* An acknowledged tag separator belongs to the live editor. A matching
   refresh should leave it intact and a block move should save the base. *)
let editor_is_clean (e : S.editing) =
  e.buffer = e.base ||
  (Option.is_none (pending_autosave_revision e.uuid)
   && trim_title e.uuid e.buffer = e.base)

let save_block_parsed ?(retract_attributes = true) uuid title =
  let title = match S.editing () with
    | Some e when e.uuid = uuid && e.buffer = title && editor_is_clean e -> e.base
    | _ -> title
  in
  let* bm = block_map_parsed uuid title in
  let opts = if retract_attributes then []
    else [kw "retract-attributes?" (Wire.Bool false)] in
  Js.Promise.resolve (op "save-block" [ bm; Wire.Map opts ])

(* Query values are hidden property blocks, so their display type cannot
   be inferred from the mounted outliner. Never parse code as a title. *)
let save_query_source ~advanced uuid title =
  let origin_repo = Runtime.repo () in
  invalidate_autosave uuid;
  let* block =
    if advanced then block_map_parsed_source ~origin_repo ~source:true uuid title
    else
      let* p = Title_refs.parse ~query:true ~origin_repo title in
      (* Empty lists prevent a second Markdown parse from adding relations. *)
      Js.Promise.resolve (Wire.Map
        [ str "block/uuid" (Wire.Uuid uuid)
        ; str "block/title" (Wire.String p.title)
        ; str "block/refs" (Wire.List p.refs)
        ; str "block/tags" (Wire.List p.tags) ])
  in
  Js.Promise.resolve (op "save-block" [ block; Wire.Map [] ])

(* the block/title form saved_block_map persists — commit-title overrides
   paint this so the post-edit DOM already shows the normalized text
   (markdown heading stripped) instead of the raw buffer *)
let normalized_title uuid title =
  match markdown_heading_level title with
  | Some lvl when not (source_block uuid) ->
      strip_markdown_heading title lvl
  | _ -> title

let insert_blocks ?(bottom = false) ?replace_empty_target
    blocks target_uuid ~sibling =
  op "insert-blocks"
    [ Wire.List blocks
    ; Wire.Uuid target_uuid
    ; Wire.Map
        ([ kw "sibling?" (Wire.Bool sibling)
         ; kw "keep-uuid?" (Wire.Bool true)
         ; kw "bottom?" (Wire.Bool bottom)
         ; kw "outliner-op" (Wire.Keyword "insert-blocks")
         ]
        @ Option.to_list (Option.map (fun replace ->
              kw "replace-empty-target?" (Wire.Bool replace)) replace_empty_target))
    ]

let delete_blocks ?(discard_empty_library_page = false) uuids =
  let opts =
    if discard_empty_library_page then
      Wire.Map [ kw "discard-empty-library-page?" (Wire.Bool true) ]
    else Wire.Map []
  in
  op "delete-blocks" [ uuids_list uuids; opts ]

let paste_blocks blocks target_uuid ~cut ~sibling ~replace_empty =
  op "insert-blocks"
    [ Wire.Array blocks
    ; Wire.Uuid target_uuid
    ; Wire.Map
        [ kw "sibling?" (Wire.Bool sibling)
        ; kw "keep-uuid?" (Wire.Bool cut)
        ; kw "ordered-list?" (Wire.Bool false)
        ; kw "replace-empty-target?" (Wire.Bool replace_empty)
        ; kw "outliner-op" (Wire.Keyword "paste")
        ]
    ]

let move_blocks uuids target_uuid ~sibling =
  op "move-blocks"
    [ uuids_list uuids
    ; Wire.Uuid target_uuid
    ; Wire.Map [ kw "sibling?" (Wire.Bool sibling) ]
    ]

let move_blocks_before uuids target_uuid =
  op "move-blocks"
    [ uuids_list uuids
    ; Wire.Uuid target_uuid
    ; Wire.Map [ kw "relative-position" (Wire.String "before") ]
    ]

(* cljs :bottom? — append as last children of target *)
let move_blocks_bottom uuids target_uuid =
  op "move-blocks"
    [ uuids_list uuids
    ; Wire.Uuid target_uuid
    ; Wire.Map
        [ kw "sibling?" (Wire.Bool false); kw "bottom?" (Wire.Bool true) ]
    ]

(* move to the top of target's children — cljs :top? *)
let move_blocks_top ?property uuids target_uuid =
  op "move-blocks"
    [ uuids_list uuids
    ; Wire.Uuid target_uuid
    ; Wire.Map
        ([ kw "sibling?" (Wire.Bool false); kw "top?" (Wire.Bool true) ]
         @ Option.to_list (Option.map (fun ident ->
             kw "created-from-property" (Wire.Keyword ident)) property))
    ]

let move_up_down uuids up =
  op "move-blocks-up-down" [ uuids_list uuids; Wire.Bool up ]

let indent_outdent ?parent_original ~logical uuids indent =
  (* cljs indent-outdent-blocks! passes :parent-original = the embed block
     when the moved block is rendered inside a page embed — outdent then
     targets the linking block, not the embedded child's data parent *)
  let opts = Wire.Map
    (kw "logical-outdenting?" (Wire.Bool logical) ::
     match parent_original with
     | Some u ->
         [ kw "parent-original"
             (Wire.Map [ kw "block/uuid" (Wire.Uuid u) ]) ]
     | None -> [])
  in
  op "indent-outdent-blocks" [ uuids_list uuids; Wire.Bool indent; opts ]

let collapse_expand pairs =
  op "collapse-expand-blocks"
    [ Wire.List
        (List.map
           (fun (u, collapsed) ->
             match block_map u with
             | Wire.Map kvs ->
                 Wire.Map (kvs @ [ str "block/collapsed?" (Wire.Bool collapsed) ])
             | _ -> Wire.Map [])
           pairs)
    ; Wire.Map []
    ]

(* cljs <create! defaults :split-namespace? true — a "Foo/Bar" title
   creates the namespace parents instead of failing name validation *)
let create_page title =
  op "create-page"
    [ Wire.String title
    ; Wire.Map [ kw "split-namespace?" (Wire.Bool true) ]
    ]

let create_class title =
  op "create-page"
    [ Wire.String title
    ; Wire.Map
        [ kw "class?" (Wire.Bool true)
        ; kw "split-namespace?" (Wire.Bool true)
        ]
    ]

let set_block_property uuid prop v =
  op "set-block-property" [ Wire.Uuid uuid; Wire.Keyword prop; v ]

let pdf_highlight_color_ops ~uuid ~color ~color_id annotation =
  match Wire.get annotation "logseq.property.pdf/hl-value" with
  | Some (Wire.Map fields as value) ->
      let properties = Wire.get value "properties" in
      let color_value =
        match Option.bind properties (fun p -> Wire.get p "color") with
        | Some (Wire.String _) -> Wire.String color
        | _ -> Wire.Keyword color
      in
      let props = match properties with Some (Wire.Map xs) -> xs | _ -> [] in
      let updated = Wire.Map (Decode.map_assoc "color" color_value props) in
      let payload = Wire.Map (Decode.map_assoc "properties" updated fields) in
      Some
        [ set_block_property uuid "logseq.property.pdf/hl-color" (Wire.Int color_id)
        ; set_block_property uuid "logseq.property.pdf/hl-value" payload ]
  | _ -> None

(* cljs batch-set-property! — {:entity-id? true} means v is already a
   resolved db/id and skips ref-value conversion *)
let batch_set_property uuids prop v ~entity_id =
  op "batch-set-property"
    [ uuids_list uuids
    ; Wire.Keyword prop
    ; v
    ; Wire.Map [ kw "entity-id?" (Wire.Bool entity_id) ]
    ]

let remove_block_property uuid prop =
  op "remove-block-property" [ Wire.Uuid uuid; Wire.Keyword prop ]

(* cljs insert-template! passes replace-empty-target? so a blank target
   block is reused instead of left empty *)
let apply_template template_uuid target_uuid =
  op "apply-template"
    [ Wire.Uuid template_uuid
    ; Wire.Uuid target_uuid
    ; Wire.Map [ kw "replace-empty-target?" (Wire.Bool true) ]
    ]

(* mirror :block/collapsed? from the raw wire into editor state — the
   decoded Model.block drops it *)
let rec collect_blocks ~collapsed set (w : Wire.t) =
  match w with
  | Wire.Array xs | Wire.List xs ->
      List.fold_left (collect_blocks ~collapsed) set xs
  | _ -> (
      let set =
        match Wire.map_get_uuid w "block/uuid" with
        | Some u when (Wire.get w "block/collapsed?" = Some (Wire.Bool true)) = collapsed ->
            S.String_set.add u set
        | _ -> set
      in
      match Wire.get w "block/children" with
      | Some children -> collect_blocks ~collapsed set children
      | None -> set)

let collect_collapsed = collect_blocks ~collapsed:true

(* Several pages can be on screen. Loading one of them must not unfold the
   blocks of the others, so what was known about other blocks stays. *)
let set_collapsed ?current set =
  let apply st =
    if Option.fold ~none:true ~some:(fun f -> f ()) current then
      { st with S.collapsed = S.String_set.union set st.S.collapsed }
    else st
  in
  (* on an empty page the first op's refresh runs before any block_row has
     mounted the editor state — defer the sync until ensure *)
  if S.ready () then S.set_silent apply
  else S.defer_init apply

let merge_collapsed ?current add rem =
  let apply st =
    if Option.fold ~none:true ~some:(fun f -> f ()) current then
      { st with
        S.collapsed =
          S.String_set.union add (S.String_set.diff st.S.collapsed rem)
      }
    else st
  in
  if S.ready () then S.set_silent apply
  else S.defer_init apply

let block_ref_counts ?(current = fun () -> true) repo uuids =
  let uuids = List.sort_uniq String.compare uuids in
  let counts = Hashtbl.create (List.length uuids) in
  let rec fetch = function
    | [] -> Js.Promise.resolve counts
    | _ when not (current ()) -> Js.Promise.resolve counts
    | batch :: rest ->
        let key = Views_wire.key_ref_counts batch in
        let* snapshot = Runtime.invoke2 "thread-api/get-render-snapshots" (Wire.String repo)
            (Wire.Map [Wire.kw "blocks", Wire.Array []; Wire.kw "children", Wire.Array [];
              Wire.kw "resources", Wire.Array [key]]) in
        check_loader_result snapshot;
        (match Views_wire.snapshot_slot_value snapshot key with
         | Some (Wire.Map pairs) ->
             List.iter (function
               | Wire.Uuid uuid, Wire.Int n when n >= 0 -> Hashtbl.replace counts uuid n
               | _ -> failwith "Invalid block reference count") pairs;
             if not (List.for_all (Hashtbl.mem counts) batch) then
               failwith "Missing block reference count"
         | Some value -> check_loader_result value; failwith "Invalid block reference counts"
         | None -> failwith "Missing block reference counts");
        fetch rest
  in
  fetch (Views_wire.ref_count_batches uuids)

let tree_ref_counts ?current repo blocks =
  let rec collect acc blocks = List.fold_left (fun acc (b : Model.block) ->
    collect (match b.block_uuid with Some uuid -> uuid :: acc | None -> acc)
      b.block_children) acc blocks in
  block_ref_counts ?current repo (collect [] blocks)

let resolve_embed_ref_counts repo blocks =
  let* counts = tree_ref_counts repo blocks in
  let rec apply blocks = List.map (fun (b : Model.block) ->
    {b with Model.block_ref_count = (match b.block_uuid with
       | Some uuid -> Hashtbl.find counts uuid | None -> b.block_ref_count);
      block_children = apply b.block_children}) blocks in
  Js.Promise.resolve (apply blocks)

(* Fetch the linked entity's blocks for every :block/link (embed) block in
   a decoded tree and attach them as block_embed_children. Recurses into
   fetched trees; [ancestors] is the chain of linked db ids guarding
   self-embed loops, [collapsed] accumulates :block/collapsed? flags from
   the embed wires (Decode drops the flag). *)
let rec fill_embed_children_at ?level ~current repo ancestors collapsed
    (blocks : Model.block list) : Model.block list Js.Promise.t =
  (* siblings fetch their children/embed trees in parallel —
     Promise.all preserves list order; the ancestors set still guards
     self-embed loops *)
  let item_p (b : Model.block) =
    (* Zoomed rows can arrive without levels. Ordinary children nest one
       level deeper, while the linked root replaces its host in place. *)
    let level = Option.value level ~default:b.block_level in
    let children_p =
      fill_embed_children_at ~level:(level + 1) ~current repo ancestors collapsed
        b.Model.block_children
    in
    let embed_p =
      match b.Model.block_link with
      | Some link_id when current () && not (List.mem link_id ancestors) ->
          let* w =
            Runtime.invoke3 "thread-api/get-page-blocks-tree"
              (Wire.String repo) (Wire.Int link_id) Wire.Nil
          in
          check_loader_result w;
          if not (current ()) then Js.Promise.resolve [] else begin
          collapsed := collect_collapsed !collapsed w;
          let blocks = Decode.blocks_of_wire w in
          let* roots =
            match blocks with
            | root :: _ when root.Model.block_db_id = Some link_id ->
                Js.Promise.resolve blocks
            | _ ->
                let* entities = Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
                    (Wire.Array [Wire.Map [Wire.String "id", Wire.Int link_id;
                      Wire.String "opts", Wire.Map []]]) in
                check_loader_result entities;
                let pairs = match entities with
                  | Wire.Array pairs | Wire.List pairs -> pairs
                  | _ -> failwith "Expected linked entity results" in
                let root = match pairs with
                  | [pair] -> (match Wire.block_of_pair pair with
                      | Some entity ->
                          collapsed := collect_collapsed !collapsed entity;
                          Decode.block_of_wire entity
                      | None -> failwith "Linked entity is unavailable")
                  | _ -> failwith "Expected one linked entity" in
                Js.Promise.resolve [{root with Model.block_children = blocks;
                  block_default_collapsed = false}]
          in
          if not (current ()) then Js.Promise.resolve [] else
          let* roots = resolve_embed_ref_counts repo roots in
          fill_embed_children_at ~level ~current repo (link_id :: ancestors) collapsed roots
          end
      | _ -> Js.Promise.resolve []
    in
    let* a = Js.Promise.all [| children_p; embed_p |] in
    Js.Promise.resolve
      { b with
        Model.block_level = level
      ; block_children = a.(0)
      ; block_embed_children = a.(1)
      }
  in
  let* arr = Js.Promise.all (Array.of_list (List.map item_p blocks)) in
  Js.Promise.resolve (Array.to_list arr)

let fill_embed_children ?(current = fun () -> true) repo ancestors collapsed blocks =
  fill_embed_children_at ~current repo ancestors collapsed blocks

let ancestors_of (page : Model.page) =
  match page.Model.page_db_id with Some id -> [ id ] | None -> []

(* block/tags arrives as {:db/id} stubs — cljs resolves tag entities live
   off datascript; we batch-resolve title/ident/hidden via get-blocks and
   rewrite the model before rendering. Internal classes (Page, Property,
   …) and hidden tags never render as .block-tag chips, matching
   db-class/internal-tags + block.cljs tags-cp. *)
let internal_tag_ident (ident : string) : bool =
  List.mem ident
    [ "logseq.class/Page"; "logseq.class/Property"; "logseq.class/Tag";
      "logseq.class/Root"; "logseq.class/Asset" ]

let rec collect_tag_ids acc (b : Model.block) =
  List.fold_left collect_tag_ids (List.rev_append b.Model.block_tag_ids acc)
    b.block_children

(* (db-id, (title, ident, hidden, uuid, icon)) per tag entity *)
let tag_metadata blk =
  match Wire.map_get_int blk "db/id", Wire.map_get_string blk "block/title" with
  | Some id, Some title ->
      let ident = match Wire.get blk "db/ident" with
        | Some (Wire.Keyword ident | Wire.String ident) -> ident
        | _ -> "" in
      Some (id, (title, ident, Decode.tag_hidden blk,
        Option.value (Wire.map_get_uuid blk "block/uuid") ~default:"", Node_icon.own blk))
  | _ -> None

let tag_titles repo ids =
  let* w =
    Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
      (Wire.Array
         (List.map
            (fun i ->
              Wire.Map
                [ (Wire.String "id", Wire.Int i)
                ; ( Wire.String "opts"
                  , Wire.Map
                      [ ( Wire.String "properties"
                        , Wire.Array
                            [ Wire.Keyword "db/ident"
                            ; Wire.Keyword "logseq.property/icon"
                            ; Wire.Keyword
                                "logseq.property.class/hide-from-node" ])
                      ]) ])
            ids))
  in
  check_loader_result w;
  Js.Promise.resolve
    (List.filter_map (fun pair -> Option.bind (Wire.block_of_pair pair) tag_metadata)
       (Wire.elems w))

let tag_titles_from_tree tree =
  let tags = Hashtbl.create 16 in
  let get_elems w key = Option.fold ~none:[] ~some:Wire.elems (Wire.get w key) in
  let rec collect block =
    List.iter (fun tag ->
      match Wire.map_get_uuid tag "block/uuid", tag_metadata tag with
      | Some _, Some (id, metadata) -> Hashtbl.replace tags id metadata
      | _ -> ()) (get_elems block "block/tags");
    List.iter collect (get_elems block "block/children") in
  List.iter collect (Wire.elems tree);
  fun repo ids ->
    let known, missing = List.partition (Hashtbl.mem tags) ids in
    let* titles = if missing = [] then Js.Promise.resolve [] else tag_titles repo missing in
    Js.Promise.resolve (List.map (fun id -> id, Hashtbl.find tags id) known @ titles)

let resolve_block_tags_for ?(load_titles = tag_titles) repo (blocks : Model.block list) :
    Model.block list Js.Promise.t =
  let ids =
    List.sort_uniq compare (List.fold_left collect_tag_ids [] blocks)
  in
  match ids with
  | [] -> Js.Promise.resolve blocks
  | _ -> (
      match repo with
      | None -> Js.Promise.resolve blocks
      | Some repo ->
          let* titles = load_titles repo ids in
          let rec fill (b : Model.block) =
            let resolved =
              List.filter_map
                (fun i ->
                  Option.map (fun r -> (i, r))
                    (List.assoc_opt i titles))
                b.Model.block_tag_ids
            in
            let idents =
              List.map (fun (_, (_, i, _, _, _)) -> i) resolved
            in
            let visible =
              List.filter
                (fun (_, (_, ident, hidden, _uuid, _icon)) ->
                  not hidden && not (internal_tag_ident ident))
                resolved
            in
            { b with
              Model.block_tags =
                List.map (fun (_, (t, _, _, _, _)) -> t) visible
            ; block_tag_uuids =
                List.map (fun (_, (_, _, _, u, _)) -> u) visible
            ; (* block_tag_idents stays unfiltered: internal
                 classes (Page, Comments, Query, …) drive the
                 node icon and structural checks even though
                 they never render as chips *)
              block_tag_idents = idents
            ; block_chip_idents =
                List.map (fun (_, (_, ident, _, _, _)) -> ident) visible
            ; block_tag_db_ids =
                List.map (fun (i, _) -> i) visible
            ; block_tag_icons =
                resolved |> List.sort (fun (a, _) (b, _) -> Int.compare a b)
                |> List.filter_map (fun (_, (_, _, _, _, icon)) -> icon)
            ; block_is_comments_area =
                List.mem "logseq.class/Comments" idents
            ; block_is_comment =
                List.mem "logseq.class/Comment" idents
            ; block_children = List.map fill b.block_children
            }
          in
          Js.Promise.resolve (List.map fill blocks))

let resolve_block_tags blocks =
  resolve_block_tags_for (Runtime.model ()).Model.repo blocks

let fetch_page_parents repo uuid : Model.block list Js.Promise.t =
  let* parents_w =
    Runtime.invoke3 "thread-api/get-block-parents" (Wire.String repo)
      (Wire.List [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ])
      (Wire.Int 1000)
  in
  check_loader_result parents_w;
  Js.Promise.resolve
    (Wire.elems parents_w
     |> List.filter_map (fun w ->
            match w with
            | Wire.Map _ -> Some (Decode.block_of_wire w)
            | _ -> None))

(* Worker ldb/recycled? including ancestor soft-deletes — used after
   history/subscription refreshes so undo of delete-page clears the
   recycle shell (page_recycled is otherwise sticky from route load). *)
let fetch_page_recycle_state repo (page : Model.page) =
  match page.Model.page_uuid with
  | None -> Js.Promise.resolve (page.page_recycled, page.page_can_restore)
  | Some u ->
      let* info =
        Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo)
          (Wire.Uuid u)
      in
      check_loader_result info;
      Js.Promise.resolve (Decode.page_recycle_state info)

(* the page entity's own block/tags -> resolved titles (page-title chips) *)
let resolve_page_tags ?(refresh_title=false) repo (page : Model.page) : Model.page Js.Promise.t =
  (* Prefer UUID — title "Asset" collides with logseq.property/asset
     (lower eid), which made the Asset class page show "# Property". *)
  let* w =
    match page.Model.page_uuid with
    | Some uuid ->
        Runtime.invoke2 "thread-api/get-case-page" (Wire.String repo)
          (Wire.Uuid uuid)
    | None ->
        Runtime.invoke2 "thread-api/get-case-page" (Wire.String repo)
          (Wire.String page.Model.page_title)
  in
  check_loader_result w;
  let page =
    match Wire.map_get_string w "block/title" with
    | Some title when refresh_title && page.page_journal_day = None
                      && title <> "" && title <> page.page_title ->
        { page with page_title = title; page_navigation_title = None }
    | _ -> page in
  (* get-case-page encodes multi-ref values as a plain set of
            entity ids (unlike the {:db/id} stubs in entity maps) *)
  let ids =
    match Wire.get w "block/tags" with
    | Some (Wire.List xs) | Some (Wire.Array xs) | Some (Wire.Set xs) ->
        List.filter_map
          (fun t ->
            match t with
            | Wire.Int _ | Wire.Int64 _ -> Wire.as_int t
            | Wire.Tagged (_, inner) -> Wire.map_get_int inner "db/id"
            | w -> Wire.map_get_int w "db/id")
          xs
    | _ -> []
  in
  let* titles = match ids with
    | [] -> Js.Promise.resolve []
    | _ -> tag_titles repo ids in
  (* the built-in Page class is implicit on every page —
            cljs never renders it as a chip *)
  let keep (i, (_, ident, _, _, _)) =
    List.mem i ids && ident <> "logseq.class/Page"
  in
  let kept = List.filter keep titles in
  let* page_recycled, page_can_restore = fetch_page_recycle_state repo page in
  let* page_parents =
    match page.page_uuid with
    | Some uuid when page_recycled <> page.page_recycled -> fetch_page_parents repo uuid
    | _ -> Js.Promise.resolve page.page_parents
  in
  Js.Promise.resolve
    { page with
      Model.page_icon = Node_icon.own w
    ; page_tags =
        List.map (fun (_, (t, _, _, _, _)) -> t) kept
    ; page_tag_idents =
        List.map (fun (_, (_, ident, _, _, _)) -> ident) kept
    ; page_tag_uuids =
        List.map (fun (_, (_, _, _, u, _)) -> u) kept
    ; page_tag_db_ids =
        List.map (fun (i, _) -> i) kept
    ; page_hidden_tag_ids =
        List.filter_map (fun (id, (_, _, hidden, _, _)) ->
          if hidden then Some id else None) kept
    ; page_tag_icons =
        titles |> List.sort (fun (a, _) (b, _) -> Int.compare a b)
        |> List.filter_map (fun (_, (_, _, _, _, icon)) -> icon)
    ; page_internal =
        List.exists
          (fun (i, (_, ident, _hidden, _uuid, _icon)) ->
            List.mem i ids
            && ident = "logseq.class/Page")
          titles
    ; page_recycled
    ; page_can_restore
    ; page_parents
    ; page_long_form =
        Wire.get w "logseq.property/long-form?" = Some (Wire.Bool true)
    }

(* block zoom: the route root is a block, not a page — refetch it via
   get-blocks (get-page-blocks-tree would return its children or nothing).
   Returns the raw wire list like get-page-blocks-tree. *)
let fetch_zoom_blocks repo uuid : Wire.t Js.Promise.t =
  let* w =
    Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
      (Wire.Array
         [ Wire.Map
             [ (Wire.String "id", Wire.Uuid uuid)
             ; ( Wire.String "opts"
               , Wire.Map
                   [ (Wire.Keyword "children?", Wire.Bool true)
                   ; (* a container's root always renders its children,
                        even when collapsed in the page — fetch them *)
                     ( Wire.Keyword "include-collapsed-children?"
                     , Wire.Bool true )
                   ] )
             ]
         ])
  in
  check_loader_result w;
  match Wire.elems w with
  | [ pair ] -> (
      let blk =
        (* the pair's flat `children` carry the full maps; splice
           them into block/children before decoding *)
        match Decode.nest_get_blocks pair with
        | Some w -> Some w
        | None -> Wire.block_of_pair pair
      in
      (match blk with
       | Some (Wire.Map _ as blk) ->
           Js.Promise.resolve (Wire.List [ blk ])
       | _ -> Js.Promise.resolve (Wire.List [])))
  | _ -> Js.Promise.resolve (Wire.List [])

(* [[...]] tokens inside a display title — name refs and uuid refs
   alike *)
let title_ref_tokens (title : string) : string list =
  let n = String.length title in
  let toks = ref [] in
  let rec scan i =
    if i + 3 >= n then ()
    else if title.[i] = '[' && title.[i + 1] = '[' then (
      let rec close j =
        if j + 1 >= n then -1
        else if title.[j] = ']' && title.[j + 1] = ']' then j
        else close (j + 1)
      in
      let c = close (i + 2) in
      if c > i + 2 then (
        toks := String.sub title (i + 2) (c - i - 2) :: !toks;
        scan (c + 2))
      else scan (i + 1))
    else scan (i + 1)
  in
  scan 0;
  List.rev !toks

(* one get-blocks batch resolving the supplied names and UUIDs —
   primes the pull caches so anchors mount on hits instead of paying a
   thread-api/pull each (the N+1 pull storm the nav profile shows) *)
let prefetch_ref_tokens ~current repo toks =
  let names, uuids =
    List.fold_left
      (fun (ns, us) tok ->
        if Block_parse.uuid_shaped tok then (ns, tok :: us)
        else if String.trim tok <> "" then
          (String.lowercase_ascii tok :: ns, us)
        else (ns, us))
      ([], []) toks
  in
  let cache = Render_inline.repo_cache repo in
  let uuids = List.filter (fun uuid -> not (Hashtbl.mem cache.c_uuid_meta uuid)) uuids in
  let names = List.filter (fun name ->
      match Hashtbl.find_opt cache.c_name_uuid name with
      | Some "" -> false
      | Some uuid -> not (Hashtbl.mem cache.c_uuid_meta uuid)
      | None -> true) names in
  let props =
    Wire.Map
      [ ( Wire.Keyword "properties"
        , Wire.Array Render_inline.ref_meta_properties) ]
  in
  let reqs =
    List.map
      (fun u ->
        (* get-blocks resolves String/Uuid ids only — lookup-refs are
           unsupported on this endpoint *)
        Wire.Map
          [ (Wire.String "id", Wire.Uuid u); (Wire.String "opts", props) ])
      (List.sort_uniq String.compare uuids)
    @ List.map
        (fun nm ->
          Wire.Map
            [ (Wire.String "id", Wire.String nm)
            ; (Wire.String "opts", props) ])
        (List.sort_uniq String.compare names)
  in
  match reqs with
  | [] -> Js.Promise.resolve ()
  | _ when not (current ()) -> Js.Promise.resolve ()
  | _ ->
      let generation = !Render_inline.name_generation in
      (let* w =
         Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
           (Wire.Array reqs)
       in
       check_loader_result w;
       if current () then Render_inline.prime_pull_caches ~generation repo w;
       Js.Promise.resolve ())

let prefetch_title_refs ~current repo (titles : string list) :
    unit Js.Promise.t =
  let toks =
    List.fold_left
      (fun acc title -> List.rev_append (title_ref_tokens title) acc)
      [] titles
  in
  prefetch_ref_tokens ~current repo toks

let prefetch_anchor_refs_for ~current repo (blocks : Model.block list) :
    unit Js.Promise.t =
  let rec collect acc (b : Model.block) =
    List.fold_left collect (b.Model.block_title :: acc) b.Model.block_children
  in
  prefetch_title_refs ~current repo (List.fold_left collect [] blocks)

let prefetch_anchor_refs repo blocks =
  let context = Runtime.model () in
  prefetch_anchor_refs_for ~current:(fun () -> context_current context) repo blocks

(* shared page-blocks pipeline: collapse-state collection → embed-children
   fill → collapse application → library view filter → tag-title resolution. *)
let blocks_of_tree_wire_for ~current ?(prefetch_refs = true)
    ?(publish_collapsed = fun ~current collapsed -> set_collapsed ~current collapsed)
    repo (p : Model.page) blocks_w =
  check_loader_result blocks_w;
  let load_titles = tag_titles_from_tree blocks_w in
  let folded = collect_collapsed S.String_set.empty blocks_w in
  let unfolded = collect_blocks ~collapsed:false S.String_set.empty blocks_w in
  let collapsed = ref folded in
  merge_collapsed ~current S.String_set.empty unfolded;
  let decoded = Decode.blocks_of_wire blocks_w in
  let refs = if prefetch_refs then prefetch_anchor_refs_for ~current repo decoded
    else Js.Promise.resolve () in
  let* blocks = fill_embed_children ~current repo (ancestors_of p) collapsed decoded in
  if not (current ()) then Js.Promise.resolve blocks else begin
    publish_collapsed ~current !collapsed;
    let resolved = resolve_block_tags_for ~load_titles (Some repo)
      (Decode.view_blocks ~library:p.Model.page_is_library blocks) in
    let* () = refs in
    resolved
  end

let blocks_of_tree_wire repo p blocks_w =
  let context = Runtime.model () in
  blocks_of_tree_wire_for ~current:(fun () -> context_current context) repo p blocks_w

(* query priming is registered by the views layer (which depends on
   this module — a direct call would close a dependency cycle). The
   default no-op keeps non-view hosts working. *)
let prime_queries_hook : (?visible_rows:int -> string list -> unit Js.Promise.t) ref =
  ref (fun ?visible_rows:_ _ -> Js.Promise.resolve ())

let fetch_page_tree_for ~current ~prefetch_refs ?publish_collapsed repo (p : Model.page) =
  let* v =
    Runtime.invoke3 "thread-api/get-page-blocks-tree" (Wire.String repo)
      (Wire.page_ref
         (Option.value p.Model.page_uuid ~default:p.Model.page_title))
      Wire.Nil
  in
  if not (current ()) then Js.Promise.resolve [] else
  let* blocks = blocks_of_tree_wire_for ~current ~prefetch_refs ?publish_collapsed repo p v in
  if not (current ()) then Js.Promise.resolve [] else
  Js.Promise.resolve (Model.page_outliner_blocks p blocks)

let query_uuids_of_rows ?(collapsed = S.String_set.empty) rows =
  List.fold_left (fun queries (block : Model.block) ->
    match block.block_uuid with
    | Some uuid
      when List.mem "logseq.class/Query" block.block_tag_idents ->
        let block =
          if S.String_set.mem uuid collapsed then
            { block with Model.block_default_collapsed = true }
          else block
        in
        if Editor_state.effective_collapsed ~scope:"main" block then queries
        else uuid :: queries
    | _ -> queries) [] rows

let prime_query_rows ~current ?collapsed ?visible_query_rows rows =
  let queries = query_uuids_of_rows ?collapsed rows in
  if queries <> [] && current () && Sys.getenv_opt "LOGSEQ_NO_PRIME" <> Some "1"
  then !prime_queries_hook ?visible_rows:visible_query_rows queries
  else Js.Promise.resolve ()

(* The input is flat. Following children here would cross the viewport boundary. *)
let prime_rows ~current ?collapsed ?task ?visible_query_rows ?(prime_queries = true) rows =
  let rich = List.fold_left (fun rich (block : Model.block) ->
    match block.block_uuid with
    | Some uuid when Properties_state.block_needs_area block -> uuid :: rich
    | _ -> rich) [] rows in
  let rich = match task with None -> rich | Some uuid -> uuid :: rich in
  let* () = Properties_state.prime_block_areas ~current rich in
  if prime_queries then prime_query_rows ~current ?collapsed ?visible_query_rows rows
  else Js.Promise.resolve ()

let fetch_page_blocks_for ~current ?(initial_viewport = false)
    ?(prime_queries = true) ?publish_collapsed repo (p : Model.page) =
  let fetched_collapsed = ref S.String_set.empty in
  let capture_collapsed ~current flags =
    fetched_collapsed := S.String_set.union !fetched_collapsed flags;
    match publish_collapsed with
    | Some publish -> publish ~current flags
    | None -> set_collapsed ~current flags
  in
  let* blocks =
    fetch_page_tree_for ~current ~prefetch_refs:false
      ~publish_collapsed:capture_collapsed repo p
  in
  if not (current ()) then Js.Promise.resolve [] else
  let rec collect acc (block : Model.block) =
    List.fold_left collect (block :: acc) block.block_children in
  let all = List.fold_left collect [] blocks in
  Properties_state.prime_empty_block_areas (List.filter_map (fun block ->
    if Properties_state.block_needs_area block then None else block.Model.block_uuid) all);
  let height = Ui_services.dom_viewport_height () in
  let collapsed = !fetched_collapsed in
  let rows, visible_query_rows =
    if initial_viewport then
      fst (Outliner_projection.initial_page_window ~collapsed ~height {p with Model.page_blocks = blocks}),
      Some (int_of_float (ceil (2. *. height /. 33.)))
    else List.rev all, None in
  let refs =
    if initial_viewport then
      prefetch_title_refs ~current repo (List.map (fun (b : Model.block) -> b.Model.block_title) rows)
    else prefetch_anchor_refs_for ~current repo blocks
  in
  let task = if List.mem "logseq.class/Task" p.page_tag_idents
    then p.page_uuid else None in
  let* () = prime_rows ~current ~collapsed ?task ?visible_query_rows ~prime_queries rows in
  let* () = refs in
  if initial_viewport && current () then
    ignore
      (prefetch_title_refs ~current repo (List.map (fun (b : Model.block) -> b.Model.block_title) all)
       |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()));
  Js.Promise.resolve blocks

let fetch_page_blocks repo p =
  let context = Runtime.model () in
  fetch_page_blocks_for ~current:(fun () -> context_current context) repo p

(* cljs :block-unlinked-ref-exists resource — a cheap search-based check
   that gates whether the collapsed .unlinked-references section renders
   at all. Unlike get-unlinked-refs it must run regardless of the fold
   state (the fold control can't be clicked when the section is absent). *)
let fetch_unlinked_exists ~stale:(is_stale : unit -> bool)
    (p : Model.page) =
  match (Runtime.model ()).Model.repo, p.Model.page_uuid with
  | Some repo, Some uuid when not (p.page_is_tag || p.page_is_property) ->
      let rk =
        Wire.Array
          [ Wire.Keyword "block-unlinked-ref-exists"; Wire.Uuid uuid ]
      in
      ignore
        ((let* w =
           Runtime.invoke2 "thread-api/get-render-snapshots"
             (Wire.String repo)
             (Wire.Map
                [ (Wire.Keyword "blocks", Wire.Array [])
                ; (Wire.Keyword "children", Wire.Array [])
                ; (Wire.Keyword "resources", Wire.Array [ rk ]) ])
         in
         Js.Promise.resolve
           (match Views_wire.snapshot_slot_value w rk with
            | Some (Wire.Bool b) when not (is_stale ()) ->
                Runtime.send (Action.Unlinked_exists b)
            | _ -> ()))
         |> Js.Promise.catch (fun e ->
                Ui_services.log_error
                  ("block-unlinked-ref-exists failed", e);
                Js.Promise.resolve ()))
  | _ -> ()

(* Optimistic structure edits already splice each mounted outline.
   Mirror only accepted worker results here, in the route's flush. *)
let publish_pane_blocks_hook : (base:Model.page -> Model.page -> unit) ref =
  ref (fun ~base:_ _ -> ())

let publish_refreshed_page ?owner ~base page =
  Runtime.publish_together (fun () ->
    send_refresh ?owner (Action.Page_loaded page);
    if Option.exists ((==) page) (Runtime.model ()).route_page then
      !publish_pane_blocks_hook ~base page)

(* Refresh calls pile up during rapid editing (each op's
   apply_and_refresh plus remote sync-db-changes). Every refresh that
   lands runs a full reconcile, and a reparented row is dropped+recreated
   — the e2e bounding-xy on the editor row races exactly that node
   replacement. A stale refresh carries strictly older data than the
   in-flight one, so only the newest applies. *)
let refresh_page_then ?owner after : unit Js.Promise.t =
  let owner = refresh_owner_for owner in
  let context = Runtime.model () in
  let current () = refresh_current ?owner context in
  if !Quick_add_state.standalone then (
    let* () = Quick_add_state.refresh ~current () in
    if current () then after () else Js.Promise.resolve ())
  else match context.Model.repo, context.Model.route_page with
  | Some repo, Some base -> (
      let reserved =
        match owner with
        | None -> incr Runtime.load_gen; true
        | Some owner -> (
            match owner.cursor with
            | Some cursor when Runtime.reload_origin_current cursor ->
                incr Runtime.load_gen;
                owner.cursor <-
                  Some { cursor with reload_generation = !Runtime.load_gen };
                true
            | _ -> owner.cursor <- None; false)
      in
      if not reserved then Js.Promise.resolve () else (
      fetch_unlinked_exists
        ~stale:(fun () -> not (current ()))
        base;
      let blocks_p =
        match context.route, base.Model.page_uuid with
        | Model.Block_zoom _, Some u ->
            let* v = fetch_zoom_blocks repo u in
            blocks_of_tree_wire_for ~current repo base v
        | _ -> fetch_page_blocks_for ~current repo base
      in
      (let* blocks = blocks_p in
      (* a newer refresh superseded this fetch — a stale apply
                would tear the open editor (stale model resyncs) *)
      if not (current ()) then Js.Promise.resolve ()
      else
        let page =
          { base with
            Model.page_blocks =
              Model.merge_blocks base.Model.page_blocks blocks
          }
        in
        let* page =
          (match context.route with
           | Model.Block_zoom uuid ->
               let* page_parents = fetch_page_parents repo uuid in
               Js.Promise.resolve
                 { page with Model.page_parents }
           | _ -> resolve_page_tags repo page)
        in
        (* the worker's tree is authoritative
                  again — drop committed-buffer title
                  overrides *)
        if not (current ()) then Js.Promise.resolve () else begin
        S.clear_overrides ();
        (* the user may have navigated while the
           refetch was in-flight — never
           overwrite the new route's page *)
        Ui_services.perf_mark "refresh:page-loaded";
        publish_refreshed_page ?owner ~base page;
        (* Page_loaded advances the authoritative context once. A further
           transition during publication must not restore old history. *)
        if current () then after () else Js.Promise.resolve ()
        end)
      |> Js.Promise.catch (fun e ->
             Ui_services.log_error ("refresh_page failed", e);
             (match owner with
              | Some owner ->
                  owner.outcome <-
                    Some (Runtime.Reload_failed
                            { failure_message = Ui_text.of_utf8 "refresh_page failed"
                            ; failure_cause = Some e })
              | None -> ());
             Js.Promise.resolve ())))
  | Some _, None when current () ->
      (* journals / other non-page views reload through the router hook *)
      (match owner with
       | None ->
           let* () = !Runtime.reload_current_view () in
           if current () then after () else Js.Promise.resolve ()
       | Some owner ->
           match owner.cursor with
           | Some entry when Runtime.reload_origin_current entry ->
               let* result = !Runtime.reload_current_view_owned entry in
               owner.cursor <- owned_refresh_cursor entry result;
               (match result with
                | Runtime.Reload_failed _ -> owner.outcome <- Some result
                | Runtime.Reload_published _ -> owner.published <- true
                | _ -> ());
               if current () then after () else Js.Promise.resolve ()
           | _ -> owner.cursor <- None; Js.Promise.resolve ())
  | _ -> Js.Promise.resolve ()

let refresh_page () = refresh_page_then (fun () -> Js.Promise.resolve ())

let refresh_page_owned_result entry =
  let owner = refresh_owner entry in
  if not (refresh_current ~owner (Runtime.model ())) then
    Js.Promise.resolve Runtime.Reload_superseded
  else
    (let* () = refresh_page_then ~owner (fun () -> Js.Promise.resolve ()) in
     Js.Promise.resolve (owned_refresh_result owner))
    |> Js.Promise.catch (fun cause ->
        Js.Promise.resolve
          (Runtime.Reload_failed
             { failure_message = Ui_text.of_utf8 "refresh_page failed"
             ; failure_cause = Some cause }))

(* debounced save-block for in-flight typing: cljs persists the editing
   buffer to the db on a debounce so reads (API calls, undo) see it even
   while the editor stays open *)
let save_timer = ref 0
type queued_save =
  { context : Model.t
  ; origin : Runtime.reload_origin option
  ; uuid : string
  ; title : string
  ; source : bool
  ; opts : Wire.t
  ; revision : int
  ; quick_add_revision : int
  ; editor : S.editing option
  }
let pending_save : queued_save option ref = ref None
let pending_save_ready : (unit -> unit) option ref = ref None
let autocomplete_owns_save_block : (string -> bool) ref = ref (fun _ -> false)

let set_autocomplete_save_block_owner query =
  autocomplete_owns_save_block := query

let history_opts ?(opts = Wire.Map []) ~before ~after () =
  match opts with
  | Wire.Map kvs -> Wire.Map
      (kvs @ [ kw "undo-redo/editor-info" before
             ; kw "undo-redo/editor-info-after" after ])
  | _ -> invalid_arg "outliner transaction options must be a map"

let current_history_opts opts =
  match opts with
  | Wire.Map kvs when List.mem_assoc (Wire.Keyword "undo-redo/editor-info") kvs ->
      S.history_input_before := None;
      opts
  | _ ->
      let before, after = S.consume_history_before () in
      history_opts ~opts ~before ~after ()

let clear_pending_save () =
  Ui_services.timers_clear_timeout !save_timer;
  pending_save := None;
  pending_save_ready := None

(* op names for error logging — nested op payloads are
   [[op-name ...] ...] arrays or lists wrapping the same *)
let op_names ops =
  String.concat ","
    (List.map
       (fun o ->
         match o with
         | Wire.Array (Wire.Array (Wire.Keyword name :: _) :: _)
         | Wire.List (Wire.Array (Wire.Keyword name :: _) :: _)
         | Wire.Array (Wire.Keyword name :: _) -> name
         | _ -> "?")
       ops)

let submit_result ?(invoke3 = Runtime.invoke3) ?current ?(capture_history = true)
    context opts ops : Wire.t option Js.Promise.t =
  let current =
    match current with
    | Some current -> current
    | None -> fun () -> context_current context
  in
  match context.Model.repo with
  | None -> Js.Promise.resolve None
  | Some repo ->
      let opts =
        match opts with
        | Wire.Map kvs ->
            let opts = Wire.Map (kvs @ [ kw "ui/perf-id" (perf_id ()) ]) in
            if capture_history then current_history_opts opts else opts
        | _ -> opts
      in
      let p =
        let* r = Outliner_request.submit ~origin:User_edit invoke3
            (Wire.String repo) (Wire.Array ops) opts in
        check_loader_result r;
        if Option.bind (Wire.get r "result") (fun v -> Wire.get v "embed-cycle?")
           = Some (Wire.Bool true) then (
          if current () then Toast.error (I18n.t "editor/cannot-embed-ancestor");
          Js.Promise.resolve None)
        else begin
          (* Autosave has no immediate refresh. Only its current context
             may consume the returned delta on a later broadcast. *)
          if current () then begin
            (* Master outliner pipeline clears :editor/start-pos after each tx. *)
            S.clear_editor_start_pos ();
            if not !Quick_add_state.standalone then
              Option.iter Page_delta.stash_deferred (Wire.get r "delta")
          end;
          Js.Promise.resolve (if current () then Some r else None)
        end
      in
      p |> Js.Promise.catch (fun e ->
          Ui_services.log_error ("apply-outliner-ops failed", op_names ops, e);
          if current () then Toast.error (I18n.t "ui/save-changes-error");
          p)

let take_pending_save () =
  match !pending_save with
  | None -> None
  | Some save -> clear_pending_save (); Some save

let pending_save_for uuid =
  match !pending_save with
  | Some save when save.uuid = uuid && context_current save.context -> (
      match save.editor, S.editing () with
      | Some origin, Some editor when origin.S.epoch == editor.S.epoch -> Some save
      | None, None -> Some save
      | _ -> None)
  | _ -> None

let take_pending_save_for uuid =
  match pending_save_for uuid with
  | None -> None
  | Some save -> clear_pending_save (); Some save

let accept_save ?opts uuid title =
  (match S.editing () with
   | Some e when e.S.uuid = uuid && S.is_draft e ->
       invalid_arg "Explicit editor drafts cannot enter autosave"
   | _ -> ());
  let context = Runtime.model () in
  let origin = Runtime.capture_reload_origin () in
  let source = source_block uuid in
  let editor = S.editing () in
  let opts =
    match opts with
    | Some opts -> opts
    | None -> (
        match take_pending_save_for uuid with
        | Some save -> save.opts
        | None -> current_history_opts (Wire.Map []))
  in
  incr autosave_revision;
  let save =
    { context; origin; uuid; title; source; opts; revision = !autosave_revision; editor
    ; quick_add_revision = Quick_add_state.revision () }
  in
  Hashtbl.replace autosave_revisions (context.repo, uuid) save.revision;
  save

let save_editor_matches save =
  match save.editor, S.editing () with
      | Some origin, Some editor -> origin.S.epoch == editor.S.epoch
      | None, None -> true
      | _ -> false

let save_editor_current save =
  context_current save.context && save_editor_matches save

let save_current save =
  Hashtbl.find_opt autosave_revisions (save.context.repo, save.uuid)
  = Some save.revision

let release_save save =
  if save_current save then
    Hashtbl.remove autosave_revisions (save.context.repo, save.uuid);
  notify_saves save.context.repo

let save_pending_result ?current ?resolved_ref ?(refresh_quick_add = true) save =
  if not (save_current save) then Js.Promise.resolve None else
  let previous = Hashtbl.find_opt submitted_saves save.context.repo in
  let release_queue = ref (fun () -> ()) in
  let tail = Js.Promise.make (fun ~resolve ~reject:_ ->
      release_queue := (fun () -> resolve Wire.Nil [@u]))
    |> Js.Promise.then_ (fun _ -> Js.Promise.resolve ()) in
  Hashtbl.replace submitted_saves save.context.repo tail;
  let () = begin_save save.context.repo in
  let finished = ref false in
  let finish () = if not !finished then begin
    finished := true;
    (match Hashtbl.find_opt submitted_saves save.context.repo with
     | Some current when current == tail -> Hashtbl.remove submitted_saves save.context.repo
     | _ -> ());
    !release_queue ();
    finish_save save.context.repo
  end in
  let submit () =
    if not (save_current save) then Js.Promise.resolve None else
    (* Keep the editor's display title while saving the exact reference
       selected by tag completion, even when titles collide. *)
    let title = match resolved_ref with
      | Some reference when not save.source -> Title_refs.rewrite_page_refs save.title [reference]
      | _ -> save.title in
    let* bm =
      block_map_parsed_source ~origin_repo:(Option.get save.context.repo)
        ~source:save.source save.uuid title
    in
    if not (save_current save) then Js.Promise.resolve None else
    let* result = submit_result ?current save.context save.opts [ op "save-block" [ bm; Wire.Map [] ] ] in
    let accepted = save_current save in
    if accepted then begin
      if save.context.repo = (Runtime.model ()).Model.repo then
        Option.iter (fun stored ->
            let displayed = normalized_title save.uuid save.title in
            S.settle_title_override save.uuid ~revision:save.revision ~displayed ~stored;
            (* Autosave advances the editor base before property snapshots
               refresh. A subsequent clean blur skips the explicit commit. *)
            S.notify_committed_title save.uuid displayed)
          (Wire.map_get_string bm "block/title");
      release_save save;
      if context_current save.context && Option.is_some save.editor then
        S.set_silent (fun st ->
            match st.S.editing, save.editor with
            | Some e, Some origin when e.uuid = save.uuid && e.epoch == origin.epoch
                && (e.buffer = save.title
                    (* A tag can commit trimmed prose while its editor keeps
                       the space before the trigger for continued typing. *)
                    || (not save.source && e.buffer = origin.buffer
                        && String.trim e.buffer = save.title)) ->
                { st with S.editing = Some { e with S.base = save.title } }
            | _ -> st)
    end;
    let* () =
      match accepted, result, save.editor with
      (* CodeMirror already owns the accepted source buffer; a full
         quick-add reload would remount the editor and drop focus. *)
      | true, Some _, Some editor when refresh_quick_add && editor.S.scope = "quick-add"
           && save.quick_add_revision = Quick_add_state.revision ()
           && save.context.repo = (Runtime.model ()).Model.repo
           && not (code_block save.uuid)
           && Dialogs_state.is_open "quick-add" ->
          Quick_add_state.refresh ()
          |> Js.Promise.catch (fun error ->
               Ui_services.log_error ("Quick add refresh failed", error);
               Js.Promise.resolve ())
      | _ -> Js.Promise.resolve ()
    in
    Js.Promise.resolve (if accepted then result else None)
  in
  let write = match previous with
    | None -> submit ()
    | Some previous -> let* () = previous in submit () in
  let guarded = write |> Js.Promise.catch (fun _ ->
       release_save save;
       finish ();
       write) in
  let* result = guarded in
  finish ();
  Js.Promise.resolve result

let save_pending ?current ?refresh_quick_add save =
  let* _ = save_pending_result ?current ?refresh_quick_add save in
  Js.Promise.resolve ()

let cancel_pending_save () =
  match take_pending_save () with
  | None -> ()
  | Some save ->
      if context_current save.context then release_save save
      else ignore (save_pending save)

(* Flush committed text before structural actions without transferring
   the initiating action into a new graph or route after the await. *)
let rec apply_result_for ?current context ?(flush_save = true) ?(opts = Wire.Map []) ops =
  let is_current =
    match current with
    | Some current -> current
    | None -> fun () -> context_current context
  in
  if not (is_current ()) then Js.Promise.resolve None else
  match (if flush_save then take_pending_save () else None) with
  | Some pending ->
      let opts = current_history_opts opts in
      let* () = save_pending ~current:is_current pending in
      apply_result_for ?current context ~opts ops
  | None ->
      if flush_save then Ui_services.timers_clear_timeout !save_timer;
      (match Hashtbl.find_opt submitted_saves context.Model.repo with
       | None -> submit_result ?current context opts ops
       | Some saves ->
           let opts = current_history_opts opts in
           let* () = saves in
           (* The operation already captured its block IDs and editor history.
              Focus can move while waiting for text, but still belongs to this graph. *)
           if (Runtime.model ()).Model.repo = context.Model.repo then
             submit_result ?current ~capture_history:false context opts ops
           else Js.Promise.resolve None)

let apply_result ?current ?flush_save ?opts ops =
  let context = Runtime.model () in
  let owner = refresh_owner_for None in
  let current = Option.value current
      ~default:(fun () -> refresh_current ?owner context) in
  apply_result_for ~current context ?flush_save ?opts ops

(* Derived metadata must not consume the editor cursor or flush a draft. *)
let apply_maintenance ?(options = Wire.Map []) ops =
  match (Runtime.model ()).Model.repo with
  | None -> Js.Promise.resolve ()
  | Some repo ->
      let* result = Outliner_request.submit ~origin:Maintenance Runtime.invoke3
          (Wire.String repo) (Wire.Array ops) options in
      check_loader_result result;
      Js.Promise.resolve ()

let apply ?opts ops =
  let* _ = apply_result ?opts ops in
  Js.Promise.resolve ()

(* cljs <create! title via outliner-op create-page — a journal-formatted
   title is auto-tagged :logseq.class/Journal by the worker *)
let apply_create_page title = apply [ create_page title ]

(* Resolve a calendar command before its debounced title save. The worker
   assigns the journal UUID by day. Flushing here would save the slash query. *)
let ensure_journal title =
  ignore (apply_maintenance
    [op "create-page" [Wire.String title; Wire.Map [kw "journal?" (Wire.Bool true)]]]
    |> Js.Promise.catch (fun error ->
         Ui_services.log_error ("Journal creation failed", error);
         Toast.error (I18n.t "ui/save-changes-error");
         Js.Promise.resolve ()))

(* While an editor is open a per-op fetch+rebuild starves keystroke
   dispatch under RTC traffic (~200-300ms of whole-page reconcile per
   call). Every apply already produces a sync-db-changes broadcast that
   arms the debounced route reload, so cosmetic callers (property writes)
   defer to that instead of paying the refresh inline. Structural callers
   keep [refresh_page]: follow-up steps (e.g. enter_edit on an inserted
   block) must see the new model. *)

(* the stale-commit guard for a spliced page — the resolve/fill_embeds
   roundtrips may outlive the page they were started on *)
let page_still_current (route : Model.route) (page : Model.page) =
  Runtime.route () = route
  &&
  match (Runtime.model ()).Model.route_page with
  | Some c -> c == page
  | None -> false

(* parse (uuid, title) pairs into save ops, prepend to rest, apply *)
let apply_parsed ?opts ~rest pairs =
  let context = Runtime.model () in
  let owner = refresh_owner_for None in
  let current () = refresh_current ?owner context in
  let* a =
    Js.Promise.all
      (Array.of_list (List.map (fun (u, t) -> save_block_parsed u t) pairs))
  in
  let* _ = apply_result_for ~current context ?opts (Array.to_list a @ rest) in
  Js.Promise.resolve ()

(* page-delta splice path: op responses carry the worker's render delta
   ({blocks, deleted, children, rev}) — patch only the touched rows
   instead of refetching+remounting the whole page (cljs apply-delta!).
   refresh_page is the fallback when the delta can't splice *)
let delta_helpers_for ?owner ?load_titles context (page : Model.page) : Page_delta.helpers =
  let current () = refresh_current ?owner context in
  (* the splice pipeline works in Ui_task; each enrichment hook is an
     adapter over the worker's promise fetches *)
  { Page_delta.resolve =
      (fun bs ->
        Subs_state.task_of_promise
          (match context.Model.repo with
           | None -> Js.Promise.resolve bs
           | Some repo ->
               let* () = prefetch_anchor_refs_for
                   ~current repo bs in
               resolve_block_tags_for ?load_titles (Some repo) bs))
  ; fill_embeds =
      (fun bs ->
        Subs_state.task_of_promise
          (match context.Model.repo with
           | None -> Js.Promise.resolve bs
           | Some repo ->
               let collapsed = ref S.String_set.empty in
               let* bs' =
                 fill_embed_children repo (ancestors_of page) collapsed bs
               in
               if current () then
                 merge_collapsed ~current !collapsed S.String_set.empty;
               Js.Promise.resolve bs'))
  ; merge_collapsed =
      (fun collapsed expanded ->
        if current () then merge_collapsed ~current collapsed expanded)
  ; refresh_page_fields =
      (fun p ->
        Subs_state.task_of_promise
          (match context.Model.repo with
           | Some repo -> resolve_page_tags repo p
           | None -> Js.Promise.resolve p))
  }

let delta_helpers page = delta_helpers_for (Runtime.model ()) page

(* fold the queued deferred deltas then [delta] onto [page],
   ~strict:false — op-side patches are absolute set-ops.
   Returns the merged page plus every uuid the folded deltas touched, so
   the caller can drop only the title overrides the tx caught up to *)
let apply_queued ?owner _page delta =
  let owner = refresh_owner_for owner in
  let deltas = Page_delta.drain_deferred () @ [ delta ] in
  let touched = List.concat_map Page_delta.delta_uuids deltas in
  let context = Runtime.model () in
  let current () = refresh_current ?owner context in
  let perf =
    match Sys.getenv_opt "LOGSEQ_PERF" with Some _ -> true | None -> false
  in
  let ms () = Ui_services.time_now () in
  (* fold and publish inside the apply queue so a racing arm can't
     interleave between our splice and our publish — canon rows replace
     block fields wholesale, so a stale arm publishing last would blank
     rows the newer model already advanced *)
  Subs_state.promise_of_task
    (Page_delta.with_apply_queue (fun () ->
         let ( let* ) = Ui_task.( let* ) in
         let rec attempt () =
           let checkpoint = Page_delta.checkpoint_apply () in
           match (if current () then (Runtime.model ()).Model.route_page else None) with
           | Some base -> (
               let h = delta_helpers_for ?owner context base in
               let rec go page = function
                 | _ when not (current ()) -> Ui_task.resolve None
                 | _ when not (Page_delta.checkpoint_current checkpoint) -> Ui_task.resolve (Some base)
                 | [] -> Ui_task.resolve (Some page)
                 | d :: rest -> (
                     let t0 = ms () in
                     let* applied =
                       Page_delta.apply_to_page ~strict:false h page d
                     in
                     if perf then
                       Printf.eprintf "[perf] op.apply_to_page %.1fms\n%!"
                         (ms () -. t0);
                     match applied with
                     | Page_delta.Applied page' -> go page' rest
                     | Page_delta.Unchanged -> go page rest
                     | Page_delta.Failed -> Ui_task.resolve None)
               in
               let* a = go base deltas in
               match a, (Runtime.model ()).Model.route_page with
               | Some _, Some live_page
                 when current ()
                      && live_page != base
                      && live_page.Model.page_uuid = base.Model.page_uuid
                      && Page_delta.restore_unpublished checkpoint ->
                   attempt ()
               | _ ->
                   (match a with
                    | Some page when page != base
                        && Page_delta.checkpoint_current checkpoint
                        && current ()
                        && (match (Runtime.model ()).Model.route_page with
                            | Some current -> current == base | None -> false) ->
                        let t0 = ms () in
                        Ui_services.perf_mark "splice:page-loaded";
                        publish_refreshed_page ?owner ~base page;
                        if perf then Printf.eprintf "[perf] op.send %.1fms\n%!" (ms () -. t0)
                    | _ -> ());
                   Ui_task.resolve (a, touched, deltas))
           | None -> Ui_task.resolve (None, touched, deltas)
         in attempt ()))

(* journals-route fold of the op response (+ any deferred deltas) —
   the route page lives in current_journals, so the page-route splice
   can't see it; apply each delta to the journal day it touches and
   push the changed day into its mounted item signal *)
let refresh_journals_via_delta ?owner (delta : Wire.t) : unit Js.Promise.t =
  let owner = refresh_owner_for owner in
  let context = Runtime.model () in
  let current () = refresh_current ?owner context in
  let deltas = Page_delta.drain_deferred () @ [ delta ] in
  let touched = List.concat_map Page_delta.delta_uuids deltas in
  let start_js = !Runtime.current_journals in
  let task =
    Page_delta.with_apply_queue (fun () ->
        let ( let* ) = Ui_task.( let* ) in
        let rec go js = function
          | [] -> Ui_task.resolve (Page_delta.Applied js)
          | d :: rest -> (
              let* applied =
                Page_delta.apply_to_journals ~strict:false (delta_helpers_for ?owner context)
                  js d
              in
              match applied with
              | Page_delta.Applied js' -> go js' rest
              | Page_delta.Unchanged -> go js rest
              | Page_delta.Failed -> Ui_task.resolve Page_delta.Failed)
        in
        let* merged = go start_js deltas in
        (* a navigation mid-splice emptied the journals — this publish
           would resurrect the old route's days *)
        let still_current () = current ()
            && !Runtime.current_journals == start_js in
        match merged with
        | Page_delta.Applied js' when js' != start_js && still_current () ->
            ignore (Ui_services.perf_mark "jdelta:applied");
            S.prune_overrides touched;
            send_refresh ?owner (Action.Journals_loaded js');
            Ui_task.resolve ()
        | Page_delta.Applied _ | Page_delta.Unchanged ->
            ignore (Ui_services.perf_mark "jdelta:unchanged");
            Ui_task.resolve ()
        | Page_delta.Failed -> (
            (* a touched day couldn't splice — refetch just the days the
               deltas touch, never the whole route *)
            match (if still_current () then context.Model.repo else None) with
            | Some repo -> (
                let touched_day (p : Model.page) =
                  List.exists
                    (fun d -> Page_delta.delta_touches d p)
                    deltas
                in
                let rec refetch acc = function
                  | [] -> Ui_task.resolve (List.rev acc)
                  | (p : Model.page) :: rest ->
                      if not (touched_day p) then
                        refetch (p :: acc) rest
                      else
                        let* blocks =
                          Subs_state.task_of_promise
                            (fetch_page_blocks_for
                               ~current repo p)
                        in
                        refetch
                          ({ p with
                             Model.page_blocks =
                               Model.merge_blocks p.Model.page_blocks blocks
                           }
                          :: acc)
                          rest
                in
                let* js' = refetch [] start_js in
                ignore (Ui_services.perf_mark "jdelta:refetch");
                if still_current () then (
                  S.prune_overrides touched;
                  send_refresh ?owner (Action.Journals_loaded js');
                  (* the refetched days already contain these deltas'
                     effects — marking their revs seeds the basis so the
                     next broadcast splices instead of refetching *)
                  List.iter Page_delta.note_applied_of_delta deltas);
                Ui_task.resolve ())
            | None ->
                if current () then
                  Subs_state.task_of_promise
                    (refresh_page_then ?owner (fun () -> Js.Promise.resolve ()))
                else Ui_task.resolve ()))
  in
  Subs_state.promise_of_task task
  |> Js.Promise.then_ (fun () ->
         if current () then S.prune_overrides touched;
         Js.Promise.resolve ())

(* Batch linked references so rapid Enters share a worker read per journal.
   Visible block properties refresh as soon as the edit is published. *)
let side_refresh_pending : Model.page list ref = ref []
let side_refresh_armed = ref false
let side_refresh_context : Model.t option ref = ref None

let request_side_refresh owners =
  (match !side_refresh_context with
   | Some context when not (context_current context) ->
       side_refresh_pending := []
   | _ -> ());
  side_refresh_context := Some (Runtime.model ());
  side_refresh_pending :=
    List.fold_left
      (fun acc (p : Model.page) ->
        if
          List.exists
            (fun q -> q.Model.page_uuid = p.Model.page_uuid)
            acc
        then acc
        else p :: acc)
      !side_refresh_pending owners;
  if not !side_refresh_armed then begin
    side_refresh_armed := true;
    ignore
      (Ui_services.timers_timeout
         (fun () ->
           side_refresh_armed := false;
           let owners = !side_refresh_pending in
           side_refresh_pending := [];
           let context = !side_refresh_context in
           side_refresh_context := None;
           match context with
           | Some context when context_current context ->
               List.iter
                 (fun p -> Runtime.hooks.refresh_journal_side p)
                 owners
           | _ -> ())
         250)
  end

(* Journals/Home counterpart of apply_queued: each delta belongs to
   the journal page whose tree consumes it. The owner is found via a
   uuid -> journal index over the delta's address keys (canon rows,
   tombstones, membership-patch parents) — a non-owner journal can't
   consume the patches and apply_to_page fails on it, so candidates
   are tried in order. Fold + publish inside the apply queue, like
   apply_queued. Returns false when any delta can't splice — the
   caller falls back to a full reload *)
let splice_journals_for ?owner ?(strict = false) ~props (deltas : Wire.t list) :
    bool Js.Promise.t =
  let owner = refresh_owner_for owner in
  let context = Runtime.model () in
  let current () = refresh_current ?owner context in
  let deltas = Page_delta.drain_deferred () @ deltas in
  let batch_fields = match deltas with _ :: _ :: _ -> true | _ -> false in
  let touched = List.concat_map Page_delta.delta_uuids deltas in
  let affected = List.concat_map Page_delta.delta_affected deltas in
  let build_index (js : Model.page list) =
    let idx = Hashtbl.create 512 in
    List.iteri
      (fun i (p : Model.page) ->
        (match p.Model.page_uuid with
         | Some u -> Hashtbl.replace idx u i
         | None -> ());
        let rec walk (b : Model.block) =
          (match b.Model.block_uuid with
           | Some u -> Hashtbl.replace idx u i
           | None -> ());
          List.iter walk b.Model.block_children;
          List.iter walk b.Model.block_embed_children
        in
        List.iter walk p.Model.page_blocks)
      js;
    idx
  in
  Subs_state.promise_of_task
    (Page_delta.with_apply_queue (fun () ->
         let ( let* ) = Ui_task.( let* ) in
         let rec attempt () =
           let checkpoint = Page_delta.checkpoint_apply () in
           let base = (Runtime.model ()).Model.journals in
           match (if current () then base else []) with
           | [] -> Ui_task.resolve false
           | _ ->
               let arr = Array.of_list base in
               let idx = ref (build_index base) in
               let owners = ref [] in
               let page_fields_pending = Array.make (Array.length arr) false in
               (* Read each set of tag titles once for this serialized
                  attempt. A retry creates a fresh cache. *)
               let load_titles =
                 if not batch_fields then tag_titles else
                   let found = Hashtbl.create 8 in
                   fun repo ids ->
                     match Hashtbl.find_opt found ids with
                     | Some titles -> titles
                     | None ->
                         let titles = tag_titles repo ids in
                         Hashtbl.add found ids titles;
                         titles in
               let can_publish () =
                 current () && Page_delta.checkpoint_current checkpoint
                 && (Runtime.model ()).Model.journals == base in
               let rec fold_delta ~retried d =
                 let empty =
                   match Page_delta.parse d with
                   | Some p ->
                       Page_delta.SMap.is_empty p.canon
                       && Page_delta.SSet.is_empty p.deleted
                       && Page_delta.SMap.is_empty p.patches
                   | None -> false
                 in
                 (* Saving an unchanged buffer produces an empty delta.
                    It has no journal owner and needs no route reload. *)
                 if not (Page_delta.checkpoint_current checkpoint)
                    || empty || Page_delta.delta_already_applied d then
                   Ui_task.resolve `Applied
                 else
                   let cands =
                     List.sort_uniq compare
                       (List.filter_map
                          (fun k -> Hashtbl.find_opt !idx k)
                          (Page_delta.delta_keys d))
                   in
                   let candidate i =
                     let journal = arr.(i) in
                     let helpers = delta_helpers_for ?owner ~load_titles context journal in
                     let helpers =
                       if batch_fields then
                         {helpers with Page_delta.refresh_page_fields = (fun page ->
                           page_fields_pending.(i) <- true;
                           Ui_task.resolve page)}
                       else helpers in
                     journal, helpers in
                   let* applied =
                     Page_delta.apply_journal_batch ~strict (List.map candidate cands) d in
                   match applied with
                   | Page_delta.Applied pages ->
                       List.iter2 (fun i page ->
                         if arr.(i) != page then begin
                           arr.(i) <- page;
                           owners := i :: !owners
                         end) cands pages;
                       Ui_task.resolve `Applied
                   | Page_delta.Failed -> Ui_task.resolve `Unmatched
                   | Page_delta.Unchanged when retried -> Ui_task.resolve `Unmatched
                   | Page_delta.Unchanged ->
                       (* An earlier delta may have moved or created a row. *)
                       idx := build_index (Array.to_list arr);
                       fold_delta ~retried:true d
               in
               let rec fold = function
                 | [] -> Ui_task.resolve true
                 | d :: rest -> (
                     let* r = fold_delta ~retried:false d in
                     match r with
                     | `Applied -> fold rest
                     | `Unmatched -> Ui_task.resolve false)
               in
               let is_root uuid = Array.exists (fun (page : Model.page) ->
                 page.page_uuid = Some uuid) arr in
               let* ok =
                 match Page_delta.coalesce_root_insertions ~is_root deltas with
                 | Some (wire, revs) ->
                     let* ok = fold [wire] in
                     if ok && Page_delta.checkpoint_current checkpoint
                        && Page_delta.delta_already_applied wire then
                       List.iter Page_delta.note_applied revs;
                     Ui_task.resolve ok
                 | None -> fold deltas in
               (* Membership-only changes can include the journal's own
                  entity in every delta. Fetch its current fields once
                  after all block changes have been folded. *)
               let* arr =
                 if batch_fields && ok && can_publish () then
                   let fields = Array.mapi (fun i page ->
                     if page_fields_pending.(i) then
                       (delta_helpers_for ?owner context page).Page_delta.refresh_page_fields page
                     else Ui_task.resolve page) arr in
                   Ui_task.catch (Ui_task.all fields) (fun error ->
                     ignore (Page_delta.restore_unpublished checkpoint);
                     Ui_task.reject error)
                 else Ui_task.resolve arr in
               ignore
                 (Ui_services.perf_mark
                    (if ok then "jdelta:spliced" else "jdelta:unmatched"));
               if ok && current ()
                  && (Runtime.model ()).Model.journals != base
                  && Page_delta.restore_unpublished checkpoint then
                 attempt ()
               else begin
                 if ok && can_publish () && !owners <> [] then begin
                   let journals = Array.to_list arr in
                   send_refresh ?owner (Action.Journals_spliced journals);
                   if current () then begin
                     S.prune_overrides touched;
                     request_side_refresh (List.map (Array.get arr) !owners)
                   end
                 end;
                 (* Text properties live outside journal.page_blocks. Their
                    transactions can leave every journal record unchanged,
                    including when the caller must reload an unmatched day. *)
                 if props && current () then
                   ignore (Runtime.hooks.refresh_property_areas_affected affected);
                 Ui_task.resolve ok
               end
         in attempt ()))

let splice_journals ?strict deltas = splice_journals_for ?strict ~props:false deltas

let refresh_route_via_delta ?owner (resp : Wire.t option) : unit Js.Promise.t =
  let owner = refresh_owner_for owner in
  let context = Runtime.model () in
  let current () = refresh_current ?owner context in
  if not (current ()) then Js.Promise.resolve () else
  match
    (Option.bind resp (fun r -> Wire.get r "delta"), (Runtime.model ()).Model.route_page)
  with
  | Some delta, None when !Runtime.current_journals <> [] -> (
      (* journals / other route-less views keep their pages in
         current_journals — splice the delta into the day it touches.
         Inside the Journals/Home route the splice is keyed-list
         repaint; off-route the day store still updates *)
      match Runtime.route () with
      | Model.Journals | Model.Home -> (
          let* ok = splice_journals_for ?owner ~props:true [ delta ] in
          if ok then Js.Promise.resolve ()
          else if current () then
            refresh_page_then ?owner (fun () -> Js.Promise.resolve ())
          else Js.Promise.resolve ())
      | _ -> refresh_journals_via_delta ?owner delta)
  | Some delta, Some page -> (
      let route_at_start = Runtime.route () in
      let* applied, touched, deltas = apply_queued ?owner page delta in
      match applied with
      | Some page' when page_still_current route_at_start page'
          && current () ->
          (* the spliced rows are authoritative for the uuids the tx
             touched — drop their committed-buffer title overrides like
             refresh_page does, but keep in-flight commits the tx
             didn't cover *)
          S.prune_overrides touched;
          (* the queue already published Page_loaded — a second send
             would take the not-own-commit branch and wipe basis/
             applied/deferred via Page_delta.reset right after the
             splice populated them *)
          (* the whole-tree fetch is skipped, but linked/unlinked refs
             still need their cheap refresh *)
          !Runtime.refresh_page_side page';
          (* property areas hold worker data outside the spliced model;
             the broadcast echo of this tx is deduped, so refresh their
             affected areas here or their chips stay stale. Not awaited —
             even a targeted refetch would gate the caller's next step
             (the Enter refocus mounts the new editor ~150ms late) on
             cosmetic property chips *)
          ignore
            (Runtime.hooks.refresh_property_areas_affected
               (List.concat_map Page_delta.delta_affected deltas));
          Js.Promise.resolve ()
      | Some _ ->
          (* page moved on mid-splice — this page is gone *)
          Js.Promise.resolve ()
      | None when current () ->
          refresh_page_then ?owner (fun () ->
          (* the fresh fetch contains every attempted delta — seed the
             basis so later broadcasts splice *)
          List.iter Page_delta.note_applied_of_delta deltas;
          Js.Promise.resolve ())
      | None -> Js.Promise.resolve ())
  | Some delta, None ->
      (* no page store — the fresh reload already contains the delta's
         effects; seed the basis after it so later broadcasts splice *)
      refresh_page_then ?owner (fun () ->
        Page_delta.note_applied_of_delta delta;
        Js.Promise.resolve ())
  | _ -> refresh_page_then ?owner (fun () -> Js.Promise.resolve ())

(* Quick Add owns a separate tree. Reconcile it before restoring focus,
   including operations such as selection deletion that bypass apply_and_refresh.
   A standalone capture has no underlying journal route to reload. *)
let refresh_via_delta ?owner resp =
  if not (Dialogs_state.ready () && Dialogs_state.is_open "quick-add") then
    refresh_route_via_delta ?owner resp
  else
    let context = Runtime.model () in
    let current () = refresh_current ?owner context && Dialogs_state.is_open "quick-add" in
    let* () = Quick_add_state.refresh ~current () in
    let* () =
      if not (current ()) then Js.Promise.resolve () else
      let delta = Option.bind resp (fun r -> Wire.get r "delta") in
      Option.iter (fun d -> S.prune_overrides (Page_delta.delta_uuids d)) delta;
      let affected = Option.fold ~none:[] ~some:Page_delta.delta_affected delta in
      Subs_state.promise_of_task (Runtime.hooks.refresh_property_areas_affected affected)
    in
    if !Quick_add_state.standalone || not (refresh_current ?owner context)
    then Js.Promise.resolve ()
    else refresh_route_via_delta ?owner resp

let save_committed ?(after = fun () -> ()) save =
  let owner = Option.map refresh_owner save.origin in
  let* result = save_pending_result save in
  match result, owner with
  | Some _, Some owner when save_editor_current save
      && refresh_current ~owner save.context ->
      (* save_pending_result already reconciled the draft, even if focus moved. *)
      let* () = if !Quick_add_state.standalone then Js.Promise.resolve ()
        else refresh_route_via_delta ~owner result in
      let* () = require_refresh_success owner in
      if refresh_current ~owner save.context && save_editor_matches save then after ();
      Js.Promise.resolve ()
  | _ -> Js.Promise.resolve ()

let apply_and_refresh ?opts ops =
  let context = Runtime.model () in
  let owner = refresh_owner_for None in
  let current () = refresh_current ?owner context in
  let* resp = apply_result_for ~current context ?opts ops in
  if current () then refresh_via_delta ?owner resp else Js.Promise.resolve ()

let apply_and_refresh_deferred ?opts ops =
  let context = Runtime.model () in
  let owner = refresh_owner_for None in
  let current () = refresh_current ?owner context in
  let* resp = apply_result_for ~current context ?opts ops in
  if not (current ()) then Js.Promise.resolve () else
  if !Quick_add_state.standalone then refresh_via_delta ?owner resp
  else if S.ready () && S.editing () <> None then (
    (* the deferred refresh would drop the op's delta — queue it so the
       next refresh/broadcast merges the saves it carries *)
    (match Option.bind resp (fun r -> Wire.get r "delta") with
     | Some d -> Page_delta.stash_deferred d
     | None -> ());
    Js.Promise.resolve ())
  else refresh_via_delta ?owner resp

(* cljs insert-blocks! result {:blocks [...inserted maps]} — last block's
   real uuid (keep-uuid? regenerates on collision, so callers cannot
   reuse the ids they sent) *)
let last_inserted_uuid (resp : Wire.t option) : string option =
  match Option.bind resp (fun r -> Wire.map_get r "result") with
  | Some r -> (
      match Wire.map_get r "blocks" with
      | Some (Wire.Array bs) | Some (Wire.List bs) -> (
          match List.rev bs with
          | last :: _ -> Wire.map_get_uuid last "block/uuid"
          | [] -> None)
      | _ -> None)
  | None -> None


let schedule_save uuid title =
  if not (match S.editing () with
    | Some e -> e.S.uuid = uuid && S.is_draft e
    | None -> false) then begin
  let context = Runtime.model () in
  let before =
    match pending_save_for uuid with
    | Some save ->
        S.history_input_before := None;
        Option.get (Wire.map_get save.opts "undo-redo/editor-info")
    | _ ->
        let before, _ = S.consume_history_before () in
        before
  in
  let opts = history_opts ~before ~after:(S.history_cursor ()) () in
  (match take_pending_save () with
   | Some save when save.uuid <> uuid || save.context.repo <> context.repo ->
       ignore (save_pending save)
   | _ -> ());
  let save = accept_save ~opts uuid title in
  pending_save := Some save;
  let rec save_when_ready () =
    match !pending_save with
    | Some current when current == save ->
        if context_current context
           && (S.structure_pending ()
               || !autocomplete_owns_save_block save.uuid)
        then pending_save_ready := Some save_when_ready
        else begin
          clear_pending_save ();
          ignore (save_pending save)
        end
    | _ -> ()
  in
  save_timer := Ui_services.timers_timeout save_when_ready 400
  end


let resume_pending_save () =
  if not (S.structure_pending ()) then
    match !pending_save_ready with
    | Some save -> pending_save_ready := None; save ()
    | None -> ()


let tag_ends_at source stop =
  stop = String.length source || Title_refs.is_name_end source.[stop]

(* Rewrite page UUIDs to editable names; block references retain identity.
   Reuse metadata loaded by the renderer and resolve only cache misses. *)
let title_for_edit (title : string) : string Js.Promise.t =
  let n = String.length title in
  let literal = Title_refs.source_ranges title in
  (* collect (start, end_excl, has_hash, uuid) tokens *)
  let toks = ref [] in
  let rec scan i =
    if i + 3 >= n then ()
    else if
      title.[i] = '[' && title.[i + 1] = '['
      && not (Title_refs.in_source literal i)
      && i + 40 <= n
      && Block_parse.uuid_shaped (String.sub title (i + 2) 36)
      && title.[i + 38] = ']' && title.[i + 39] = ']'
    then begin
      let has_hash = i > 0 && title.[i - 1] = '#' in
      toks := (i, i + 40, has_hash, String.sub title (i + 2) 36) :: !toks;
      scan (i + 40)
    end
    else scan (i + 1)
  in
  scan 0;
  let toks = List.rev !toks in
  match toks with
  | [] -> Js.Promise.resolve title
  | _ -> (
      match (Runtime.model ()).Model.repo with
      | None -> Js.Promise.resolve title
      | Some repo ->
          let uuids = List.sort_uniq String.compare (List.map (fun (_, _, _, u) -> u) toks) in
          let* names =
            Js.Promise.all
              (Array.of_list
                 (List.map
                    (fun u ->
                   let* meta = Render_inline.ref_meta_for_edit repo u in
                   Js.Promise.resolve
                     (match meta with
                      | Some (t, true, _) when String.trim t <> "" -> Some t
                      | _ -> None))
                    uuids))
          in
          let tbl = Hashtbl.create 8 in
          List.iter2
            (fun u n ->
              match n with Some t -> Hashtbl.replace tbl u t | None -> ())
            uuids
            (Array.to_list names);
          let b = Buffer.create n in
          let cursor = ref 0 in
          List.iter
            (fun (i, e, has_hash, u) ->
              match Hashtbl.find_opt tbl u with
              | None -> ()
              | Some t ->
                  let bare_tag =
                    has_hash && tag_ends_at title e && not (String.exists Title_refs.is_name_end t)
                  in
                  let bracketed_end = t ^ "]]" in
                  (* Keep the UUID if the label would close the ref early. *)
                  if bare_tag
                     || (t = String.trim t
                         && Title_refs.find_close bracketed_end 0
                            = Some (String.length t))
                  then begin
                    Buffer.add_substring b title !cursor
                      ((if has_hash then i - 1 else i) - !cursor);
                    if has_hash then Buffer.add_char b '#';
                    Buffer.add_string b
                      (if bare_tag then t else "[[" ^ bracketed_end);
                    cursor := e
                  end)
            toks;
          Buffer.add_substring b title !cursor (n - !cursor);
          Js.Promise.resolve (Buffer.contents b))

let title_on_entry uuid title =
  if source_block uuid then Js.Promise.resolve title
  else
    title_for_edit (if leading_break_at title 0 then title else String.trim title)

(* parse (uuid, title) pairs into save ops, prepend to rest, apply +
   splice the response delta *)
let apply_parsed_and_refresh ?opts ?(retract_attributes = true) ~rest pairs =
  let context = Runtime.model () in
  let owner = refresh_owner_for None in
  let current () = refresh_current ?owner context in
  let* a =
    Js.Promise.all
      (Array.of_list (List.map (fun (u, t) -> save_block_parsed ~retract_attributes u t) pairs))
  in
  let* resp = apply_result_for ~current context ?opts (Array.to_list a @ rest) in
  if current () then refresh_via_delta ?owner resp else Js.Promise.resolve ()

let apply_block_prefix uuid kind title =
  Option.iter release_save (take_pending_save_for uuid);
  let property key value =
    apply_parsed_and_refresh
      ~rest:[set_block_property uuid key value] [uuid, title] in
  match kind with
  | `Number -> property "logseq.property/order-list-type" (Wire.String "number")
  | `Quote -> property "logseq.property.node/display-type" (Wire.Keyword "quote")
  | `Undo_quote ->
      apply_parsed_and_refresh
        ~rest:[remove_block_property uuid "logseq.property.node/display-type"] [uuid, title]
  | `Math ->
      invalidate_autosave uuid;
      let block = Wire.Map
          [ str "block/uuid" (Wire.Uuid uuid)
          ; str "block/title" (Wire.String title)
          ; str "block/refs" (Wire.List [])
          ; str "logseq.property.node/display-type" (Wire.Keyword "math") ] in
      apply_and_refresh [op "save-block" [block; Wire.Map []]]

let apply_and_refresh_result ?opts ops =
  let context = Runtime.model () in
  let owner = refresh_owner_for None in
  let current () = refresh_current ?owner context in
  let* r = apply_result_for ~current context ?opts ops in
  let* () = if current () then refresh_via_delta ?owner r else Js.Promise.resolve () in
  Js.Promise.resolve r



let fetch_block_by_uuid repo uuid =
  let* result = Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
    (Wire.Array [Wire.Map
      [Wire.kw "id", Wire.Uuid uuid;
       Wire.kw "opts", Wire.Map [Wire.kw "children?", Wire.Bool false]]])
  in
  check_loader_result result;
  Js.Promise.resolve
    (List.find_map (fun pair ->
       match Wire.block_of_pair pair with
       | Some (Wire.Map _ as block)
         when Wire.map_get_uuid block "block/uuid" = Some uuid ->
           Some (Decode.block_of_wire block)
       | _ -> None) (Wire.elems result))

let block_for_editor_resync (context : Model.t) (e : S.editing) =
  match e.scope, context.repo with
  | "quick-add", Some repo ->
      (* The dialog keeps its own block snapshot. It can still contain
         the pre-save title when autosave advances the editor's base. *)
      fetch_block_by_uuid repo e.uuid
  | scope, Some repo
    when Option.is_some (Property_navigation.field_owner scope)
         || Option.exists (fun source -> source.S.source_kind = S.Field_editor)
           (S.block_source scope) ->
      (* Field-editor snapshots are presentation data, not a live canonical
         block source. A filtered table row can even disappear while its
         popup editor remains open, so resync must read the worker's current
         block instead of rewinding the edit to the stale opening snapshot. *)
      fetch_block_by_uuid repo e.uuid
  | _ ->
      (* External editors can outlive their debounced property data. *)
      let* () =
        if S.find_in (S.page_blocks ()) e.uuid = None then
          Subs_state.promise_of_task (Runtime.hooks.refresh_property_areas ())
        else Js.Promise.resolve ()
      in
      Js.Promise.resolve (S.find e.uuid)

(* undo/redo writes datoms straight into the db — resync the open
   editor's model so a stale buffer does not mask the restored title.
   Returns the promise so callers that move editing afterwards (paste)
   sequence after the model write *)
let resync_open_editor ?(force = false) () : unit Js.Promise.t =
  let context = Runtime.model () in
  let input_seq = !S.edit_input_seq in
  match S.editing () with
  | None -> Js.Promise.resolve ()
  | Some e when S.is_draft e -> Js.Promise.resolve ()
  | Some e when e.scope = "quick-add" && not force && not (editor_is_clean e) ->
      Js.Promise.resolve ()
  | Some e -> (
      let* block = block_for_editor_resync context e in
      if not (context_current context)
         || not (match S.editing () with
           | Some live -> live.S.epoch == e.S.epoch
           | None -> false)
      then Js.Promise.resolve () else
      match block with
      | Some b ->
          (* compare against the displayed title: committed edits carry a
             display override while the store catches up, and reading the
             raw block_title here would clobber text the worker already
             persisted *)
          let raw_title = b.Model.block_title in
          let override = Hashtbl.find_opt S.display_overrides e.uuid in
          let chosen_title = S.title_for e.uuid raw_title in
          let source = is_source_block b in
          let* title =
            if source then Js.Promise.resolve chosen_title
            else title_for_edit chosen_title
          in
          (* A caught-up store must not rewind accepted input through a
             display override. *)
          let* canonical_caught_up =
            if not force && context_current context
               && editor_is_clean e && e.S.base <> title
               && Option.is_some override
            then
              let base = normalized_title e.uuid e.S.base in
              let* editable_raw =
                if raw_title = chosen_title then Js.Promise.resolve title
                else if source then Js.Promise.resolve raw_title
                else title_for_edit raw_title
              in
              Js.Promise.resolve (editable_raw = base)
            else Js.Promise.resolve false
          in
          (* remote refresh must not clobber typed text: only
                    overwrite when the buffer is still the value the editor
                    opened with and the stored title moved since. undo/redo
                    force it — the user asked for the revert even when an
                    unsaved edit is in flight *)
          if not canonical_caught_up && context_current context
             && (force || (editor_is_clean e && e.S.base <> title)) && e.S.buffer <> title
          then
            (* Geometry may replace the model without superseding input. *)
            S.set (fun st ->
                match st.S.editing with
                | Some e'
                  when e'.uuid = e.uuid && e'.epoch == e.epoch
                       && (force
                           || (!S.edit_input_seq = input_seq
                               && e'.buffer = e.buffer && e'.base = e.base
                               && e'.scope = e.scope
                               && e'.model.version = e.model.version
                               && e'.model.caret = e.model.caret
                               && e'.model.anchor = e.model.anchor
                               && e'.model.composition = e.model.composition
                               && e'.model.composition_text = e.model.composition_text
                               && Hashtbl.find_opt S.display_overrides e.uuid
                                  = override)) ->
                    { st with
                   S.editing =
                     Some
                       { (S.with_model e'
                            (Edit_model.set_source e'.S.model title))
                         with S.base = title }
                    }
                | _ -> st);
          Js.Promise.resolve ()
      | None ->
          S.set (fun st -> { st with S.editing = None });
          Js.Promise.resolve ())

let flush_pending_save () =
  match take_pending_save () with
  | None -> Js.Promise.resolve ()
  | Some pending -> save_pending pending

(* Unload cannot wait for renderer-side reference lookups. Raw input ops are
   resolved inside the worker transaction, so the write request itself is the
   only browser-side work needed before the page goes away. *)
let flush_pending_save_for_unload () =
  match take_pending_save () with
  | None -> Js.Promise.resolve ()
  | Some save ->
      if not (save_current save) then Js.Promise.resolve ()
      else begin
        let bm =
          Wire.Map
            [ str "block/uuid" (Wire.Uuid save.uuid)
            ; str "block/title" (Wire.String save.title) ]
        in
        let opts =
          if not (!autocomplete_owns_save_block save.uuid) then save.opts
          else
            match save.opts with
            | Wire.Map kvs ->
                Wire.Map
                  (Decode.map_assoc "logseq.outliner.input/parse-options"
                     (Wire.Map
                        [ Wire.kw "logseq.outliner.input/preserve-existing-relations?",
                          Wire.Bool true ])
                     kvs)
            | _ -> save.opts
        in
        begin_save save.context.repo;
        let write =
          submit_result save.context opts
            [ op "logseq.outliner/save-block-input" [ bm; Wire.Map [] ] ]
        in
        let complete () =
          release_save save;
          finish_save save.context.repo
        in
        write
        |> Js.Promise.then_ (fun _ -> complete (); Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ -> complete (); Js.Promise.resolve ())
      end

let history_cursor result =
  match Wire.get result "editor-cursors" with
  | Some (Wire.List cursors | Wire.Array cursors) ->
      let undo = Wire.get result "undo?" = Some (Wire.Bool true) in
      List.nth_opt (if undo then cursors else List.rev cursors) 0
  | _ -> None

let restore_history ?owner ?(wait_for_properties = true) result =
  let context = Runtime.model () in
  let affected =
    match Wire.get result "delta" with
    | Some delta -> Page_delta.delta_affected delta
    | None -> []
  in
  (* Property value blocks live outside the page tree. Refresh their
     sources before rebuilding the editor from the history cursor. *)
  let* () = if wait_for_properties then
      Subs_state.promise_of_task (Runtime.hooks.refresh_property_areas_affected affected)
    else Js.Promise.resolve () in
  if refresh_current ?owner context then !(S.restore_history) result
  else Js.Promise.resolve ()

let apply_history_result ?owner result =
  let data_action = match Wire.get result "editor-cursors" with Some _ -> true | None -> false in
  match Wire.get result "ui-state-str", data_action with
  | Some (Wire.String _), false -> !(S.restore_history) result
  | _ ->
      let* () =
        match Wire.get result "delta" with
        | Some _ ->
            let* () = refresh_via_delta ?owner (Some result) in
            let main_scope = match Runtime.route () with
              | Model.Block_zoom uuid -> "zoom-" ^ uuid
              | _ -> "main" in
            let cursor_scope = Option.bind (history_cursor result) (fun cursor ->
              Wire.map_get_string cursor "scope") in
            restore_history ?owner ~wait_for_properties:(cursor_scope <> Some main_scope) result
        | None -> refresh_page_then ?owner (fun () -> restore_history ?owner result)
      in
      match owner with
      | Some owner -> require_refresh_success owner
      | None -> Js.Promise.resolve ()

let finish_history ?owner ~through ~undo result =
  check_loader_result result;
  if Wire.get result "applied?" = Some (Wire.Bool false) then begin
    Toast.error (if undo then I18n.t "editor/undo-error" else I18n.t "editor/redo-error");
    Js.Promise.resolve ()
  end else begin
    S.clear_overrides ~through ();
    apply_history_result ?owner result
  end

let run_history ?owner ~undo () =
  let context = Runtime.model () in
  let owner = refresh_owner_for owner in
  let current () = refresh_current ?owner context in
  match context.Model.repo with
  | None -> Js.Promise.resolve ()
  | Some repo ->
      let endpoint = if undo then "thread-api/undo-redo-undo" else "thread-api/undo-redo-redo" in
      (let* () = flush_pending_save () in
       let* () = await_saves repo in
       if not (current ()) then Js.Promise.resolve () else
       let through = !autosave_revision in
       let* result = Runtime.invoke1 endpoint (Wire.String repo) in
       if not (current ()) then Js.Promise.resolve ()
       else finish_history ?owner ~through ~undo result)
      |> Js.Promise.catch (fun e ->
             Ui_services.log_error ((if undo then "undo failed" else "redo failed"), e);
             Toast.error (if undo then I18n.t "editor/undo-error" else I18n.t "editor/redo-error");
             Js.Promise.resolve ())

let undo ?owner () = run_history ?owner ~undo:true ()
let redo ?owner () = run_history ?owner ~undo:false ()

(* Rendered video embeds persist their resize through the editor write
   path. The render layer owns the drag interaction; this hook owns the
   block-title rewrite + save. *)
let () =
  Render_inline.video_width_save :=
    (fun ~uuid ~name ~arguments ~occurrence ~width ->
      match S.find uuid with
      | Some b ->
          let content = b.Model.block_title in
          let content' =
            Render_inline.update_video_macro_width_in_content content ~name
              ~arguments ~occurrence width
          in
          if content' <> content then
            ignore
              (let* sop = save_block_parsed uuid content' in
               apply_and_refresh [ sop ])
      | None -> ())

(* sdk bridge (and other non-editor mutation paths) refresh the view
   through this Runtime hook *)
let () =
  Runtime.refresh_after_ops_owned := refresh_page_owned_result;
  Runtime.hooks.refresh_after_ops <-
    (fun () -> Subs_state.task_of_promise (refresh_page ()))
