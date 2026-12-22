(* Conversion-aware comparison of a seeded file-graph corpus with the DB
   produced by the importer. The corpus manifest is the source of truth for
   identity, placement and values; importer-mandated conversions (task marker
   removal, uuid-encoded refs, missing-ref cleanup, asset rewriting) are
   checked semantically rather than by comparing source Markdown byte-for-byte. *)

open Datascript

type comparison =
  { mismatches : string list
  ; mismatch_count : int
  ; checked_pages : int
  ; checked_blocks : int
  ; checked_properties : int
  ; checked_references : int
  }

type collector =
  { mutable c_rev_mismatches : string list
  ; mutable c_count : int
  }

let add_mismatch c fmt =
  Printf.ksprintf
    (fun s ->
      c.c_count <- c.c_count + 1;
      if List.length c.c_rev_mismatches < 100 then
        c.c_rev_mismatches <- s :: c.c_rev_mismatches)
    fmt

let starts_with s prefix =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

let find_sub_from s sub pos =
  let n = String.length s and m = String.length sub in
  let rec loop i =
    if i + m > n then None
    else if String.sub s i m = sub then Some i
    else loop (i + 1)
  in
  if pos > n then None else loop pos

let contains s sub = find_sub_from s sub 0 <> None

let lowercase = Unicode.lowercase
let same_text a b = lowercase a = lowercase b

let entity_uuid (e : entity) : string option =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) | Some (String u) -> Some u
  | _ -> None

let entity_title (e : entity) : string option = Ldb.string_value e "block/title"

let display_title (e : entity) : string =
  match Db_content.block_title e with
  | Some title -> title
  | None -> Option.value ~default:"" (entity_title e)

let raw_title (e : entity) : string =
  Option.value ~default:"" (entity_title e)

let split_namespace title = String.split_on_char '/' title

let leaf_name title =
  match List.rev (split_namespace title) with
  | leaf :: _ -> leaf
  | [] -> title

let namespace_ancestors_match expected_parts (e : entity) : bool =
  let rec loop actual_parts depth node =
    match actual_parts, node with
    | [], _ -> true
    | expected :: rest, Some parent when depth > 0 ->
        (match entity_title parent with
         | Some actual when same_text actual expected ->
             loop rest (depth - 1) (Ldb.ref_ent parent "block/parent")
         | _ -> false)
    | _ -> false
  in
  match List.rev expected_parts with
  | _leaf :: ancestors ->
      loop ancestors 16 (Ldb.ref_ent e "block/parent")
  | [] -> true

let entity_matches_title title (e : entity) : bool =
  let leaf = leaf_name title in
  match entity_title e with
  | Some actual when same_text actual leaf ->
      if String.contains title '/' then
        namespace_ancestors_match (split_namespace title) e
      else true
  | _ -> false

let find_page_exact (db : db) (title : string) : entity option =
  Db_test_util.find_page_by_title db title

let find_imported_page (db : db) (title : string) : entity option =
  if not (String.contains title '/') then find_page_exact db title
  else
    let leaf = leaf_name title in
    datoms db Avet ~a:"block/title" ~v:(String leaf) ()
    |> Seq.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
    |> Seq.filter (entity_matches_title title)
    |> Seq.fold_left (fun _ e -> Some e) None

let lookup_block_uuid (db : db) (uuid : string) : entity option =
  Datascript.entity db (Lookup_ref ("block/uuid", Uuid uuid))

let ref_has_uuid uuid (e : entity) : bool = entity_uuid e = Some uuid
let ref_has_title title (e : entity) : bool = entity_matches_title title e

let refs_include_title title (e : entity) : bool =
  List.exists (ref_has_title title) (Ldb.ref_ents e "block/refs")

let tags_include_title title (e : entity) : bool =
  List.exists (ref_has_title title) (Ldb.ref_ents e "block/tags")

let child_refs_include_title title (e : entity) : bool =
  let rec contains depth node =
    depth >= 0
    && (refs_include_title title node
        || List.exists (contains (depth - 1)) (Ldb.ref_ents node "block/_parent"))
  in
  List.exists (contains 3) (Ldb.ref_ents e "block/_parent")

let child_refs_include_uuid uuid (e : entity) : bool =
  let rec contains depth node =
    depth >= 0
    && (List.exists (ref_has_uuid uuid) (Ldb.ref_ents node "block/refs")
        || List.exists (contains (depth - 1)) (Ldb.ref_ents node "block/_parent"))
  in
  List.exists (contains 3) (Ldb.ref_ents e "block/_parent")

let value_as_numeric = function
  | Int64 n -> Some (Int64.to_float n)
  | Float f -> Some f
  | String s -> (try Some (float_of_string s) with _ -> None)
  | _ -> None

let numeric_string s =
  try
    ignore (float_of_string s);
    true
  with _ -> false

let page_ref_target s =
  let len = String.length s in
  if len >= 4 && String.sub s 0 2 = "[[" && String.sub s (len - 2) 2 = "]]" then
    Some (String.sub s 2 (len - 4))
  else None

let importer_property_value db (v : value) : value =
  match v with
  | Ref id ->
      (match Ldb.ent_of_id db id with
       | Some e when Option.is_some (Ldb.value e "logseq.property/created-from-property") ->
           Option.value ~default:v (Db_property.property_value_content e)
       | _ -> v)
  | _ -> v

let describe_value db (v : value) : string =
  let v = importer_property_value db v in
  match v with
  | String s -> Printf.sprintf "string:%S" s
  | Int64 n -> Printf.sprintf "int:%Ld" n
  | Float f -> Printf.sprintf "float:%g" f
  | Bool b -> Printf.sprintf "bool:%b" b
  | Keyword k -> "keyword:" ^ k
  | Uuid u -> "uuid:" ^ u
  | Ref id ->
      (match Ldb.ent_of_id db id with
       | Some e ->
           Printf.sprintf "ref:%s"
             (Option.value ~default:("#" ^ string_of_int id) (entity_title e))
       | None -> Printf.sprintf "ref:#%d" id)
  | Instant ms -> Printf.sprintf "instant:%Ld" ms
  | _ -> "other-value"

let property_value_matches db expected (values : value list) : bool =
  let values = List.map (importer_property_value db) values in
  match page_ref_target expected with
  | Some target ->
      List.exists
        (fun v ->
          match v with
          | Ref id ->
              (match Ldb.ent_of_id db id with
               | Some e -> entity_matches_title target e
               | None -> false)
          | String s -> s = expected || same_text s target
          | Set vs | List vs | Vector vs ->
              List.exists
                (fun inner ->
                  match inner with
                  | Ref id ->
                      (match Ldb.ent_of_id db id with
                       | Some e -> entity_matches_title target e
                       | None -> false)
                  | String s -> s = expected || same_text s target
                  | _ -> false)
                vs
          | _ -> false)
        values
  | None ->
      if numeric_string expected then
        let expected_float = float_of_string expected in
        List.exists
          (fun v ->
            match value_as_numeric v with
            | Some actual -> Float.abs (actual -. expected_float) < 0.000001
            | None ->
                (match v with
                 | Set vs | List vs | Vector vs ->
                     List.exists
                       (fun inner ->
                         match value_as_numeric inner with
                         | Some actual -> Float.abs (actual -. expected_float) < 0.000001
                         | None -> false)
                       vs
                 | _ -> false))
          values
      else
        List.exists
          (fun v ->
            match v with
            | String actual -> actual = expected
            | Set vs | List vs | Vector vs ->
                List.exists (function String actual -> actual = expected | _ -> false) vs
            | _ -> false)
          values

let check_properties c db ~(owner : string) (e : entity)
    (properties : (string * string) list) : int =
  List.fold_left
    (fun checked (name, expected) ->
      if name = "id" then checked
      else begin
        let ident = "user.property/" ^ name in
        let values = Ldb.values e ident in
        if values = [] then
          add_mismatch c "%s: missing property %s (expected %S)" owner ident expected
        else if not (property_value_matches db expected values) then
          add_mismatch c "%s: property %s expected %S but got [%s]" owner ident
            expected
            (String.concat "; " (List.map (describe_value db) values));
        checked + 1
      end)
    0 properties

let title_retains_base c ~(label : string) ~(base : string) (e : entity) =
  (* Missing refs and embeds are removed after extraction and the importer
     trims the resulting title edge. The long-line corpus units end in a
     separator space, so that edge whitespace is not semantic payload. *)
  let base = Unicode.trim base in
  let raw = raw_title e in
  let display = display_title e in
  if not (starts_with raw base || starts_with display base) then begin
    let actual = if String.length raw >= String.length display then raw else display in
    let common =
      let limit = min (String.length actual) (String.length base) in
      let rec loop i =
        if i < limit && actual.[i] = base.[i] then loop (i + 1) else i
      in
      loop 0
    in
    let excerpt text =
      let start = max 0 (common - 24) in
      if start >= String.length text then "<end>"
      else String.sub text start (min 120 (String.length text - start))
    in
    add_mismatch c
      "%s: title lost generated base text at byte %d (actual length %d, base length %d); actual %S; expected-base %S"
      label common (String.length actual) (String.length base)
      (excerpt actual) (excerpt base)
  end

let page_key (e : entity) : string =
  match Ldb.int_value e "block/journal-day" with
  | Some day -> "journal:" ^ string_of_int day
  | None ->
      "page:"
      ^ Option.value ~default:""
          (match Ldb.value e "block/name" with
           | Some (String name) -> Some name
           | _ -> entity_title e)

let find_blocks_with_base db base : entity list =
  datoms db Avet ~a:"block/title" ()
  |> Seq.filter_map (fun (d : datom) ->
         match d.v with
         | String title when starts_with title base -> Ldb.ent_of_id db d.e
         | _ -> None)
  |> List.of_seq

let block_lookup cfg db page block_index (block : Graph_corpus.block) : entity option =
  if block.Graph_corpus.uuid_declared then
    match block.Graph_corpus.uuid with
    | Some uuid -> lookup_block_uuid db uuid
    | None -> None
  else
    let base = Graph_corpus.base_title cfg page.Graph_corpus.index block_index in
    find_blocks_with_base db base
    |> List.find_opt (fun e -> Option.is_some (Ldb.ref_ent e "block/page"))

let compare_reference c db ~(label : string) ~(graph : Graph_corpus.graph)
    ~(page_format : string) (source : entity) (reference : Graph_corpus.reference) : int =
  let open Graph_corpus in
  (match reference.kind with
   | Page_ref ->
       (match find_imported_page db reference.target with
        | None ->
            add_mismatch c "%s: referenced page %S was not created" label reference.target
        | Some _ ->
            if not (refs_include_title reference.target source) then
              add_mismatch c "%s: block/refs does not contain page %S" label reference.target)
   | Block_ref ->
       if reference.exists then begin
         match lookup_block_uuid db reference.target with
         | None -> add_mismatch c "%s: existing block-ref target %s is absent" label reference.target
         | Some target ->
             let linked = List.exists (ref_has_uuid reference.target) (Ldb.ref_ents source "block/refs") in
             if target.id = source.id then begin
               if linked then
                 add_mismatch c "%s: self block-ref target %s was not filtered from block/refs"
                   label reference.target
             end
             else if not linked then
               add_mismatch c "%s: block/refs does not contain block target %s (target title %S)"
                 label reference.target (display_title target)
       end
       else begin
         if lookup_block_uuid db reference.target <> None then
           add_mismatch c "%s: missing block-ref target %s left a placeholder entity" label reference.target;
         if List.exists (ref_has_uuid reference.target) (Ldb.ref_ents source "block/refs") then
           add_mismatch c "%s: missing block-ref target %s remains in block/refs" label reference.target
       end
   | Tag_ref ->
       let validate_converted tag_e =
         let converted =
           match Ldb.ident_of tag_e with
           | Some ident -> starts_with ident "user.class/"
           | None -> false
         in
         if converted then begin
           if not (List.exists (fun (e : entity) -> e.id = tag_e.id) (Ldb.ref_ents source "block/tags")) then
             add_mismatch c "%s: converted tag %S is missing from block/tags" label reference.target;
           if not (List.exists (fun (e : entity) -> e.id = tag_e.id) (Ldb.ref_ents source "block/refs")) then
             add_mismatch c "%s: converted tag %S is missing from block/refs" label reference.target
         end
         else if not (refs_include_title reference.target source) then
           add_mismatch c "%s: non-converted inline tag target %S is missing from block/refs" label reference.target
       in
       let tag_entity =
         match find_imported_page db reference.target with
         | Some _ as found -> found
         | None ->
             let leaf = leaf_name reference.target in
             if leaf <> reference.target then find_imported_page db leaf else None
       in
       (match tag_entity with
        | Some tag_e -> validate_converted tag_e
        | None ->
            if reference.exists then
              add_mismatch c "%s: tag target %S was not created" label reference.target
            else if not (contains (raw_title source) reference.syntax
                         || contains (display_title source) reference.syntax) then
              add_mismatch c "%s: missing inline tag %S was neither created nor retained in the title" label reference.target)
   | Embed_page_ref ->
       if reference.exists then
         (match find_imported_page db reference.target with
          | None -> add_mismatch c "%s: embedded page %S was not created" label reference.target
          | Some _ ->
              if not (child_refs_include_title reference.target source || refs_include_title reference.target source) then
                add_mismatch c "%s: no embed child or ref points at page %S" label reference.target)
   | Embed_block_ref ->
       if reference.exists then
         (match lookup_block_uuid db reference.target with
          | None -> add_mismatch c "%s: embedded block target %s is absent" label reference.target
          | Some _ ->
              if not (child_refs_include_uuid reference.target source
                      || List.exists (ref_has_uuid reference.target) (Ldb.ref_ents source "block/refs")) then
                add_mismatch c "%s: no embed child or ref points at block %s" label reference.target)
       else if lookup_block_uuid db reference.target <> None then
         add_mismatch c "%s: missing embedded block target %s left a placeholder" label reference.target
   | Asset_ref ->
       let file_exists =
         List.exists (fun (aux : Graph_corpus.auxiliary_file) -> aux.path = reference.target)
           graph.auxiliary_files
       in
       let org_plain_markdown_link =
         page_format = "org" && starts_with reference.syntax "["
         && 
           (match find_sub_from reference.syntax "](" 0 with Some _ -> true | None -> false)
       in
       if file_exists && not org_plain_markdown_link then begin
         let extension =
           match String.rindex_opt reference.target '.' with
           | Some i -> String.sub reference.target (i + 1) (String.length reference.target - i - 1)
           | None -> ""
         in
         let basename =
           match String.rindex_opt reference.target '/' with
           | Some i -> String.sub reference.target (i + 1) (String.length reference.target - i - 1)
           | None -> reference.target
         in
         let expected_title = Db_asset.asset_name_to_title basename in
         let asset_entities =
           datoms db Avet ~a:"logseq.property.asset/type" ~v:(String extension) ()
           |> Seq.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
           |> Seq.filter (entity_matches_title expected_title)
           |> List.of_seq
         in
         let asset_entity =
           List.fold_left (fun _ e -> Some e) None asset_entities
         in
         if List.length asset_entities > 1 then
           add_mismatch c "%s: asset %S created %d duplicate entities [%s]" label reference.target
             (List.length asset_entities)
             (String.concat "; " (List.map (fun ae -> Option.value ~default:"<none>" (entity_uuid ae)) asset_entities));
         match asset_entity with
         | None ->
             add_mismatch c "%s: existing asset %S did not create asset %S" label reference.target expected_title
         | Some asset_e ->
             if not (List.exists (fun (e : entity) -> e.id = asset_e.id) (Ldb.ref_ents source "block/refs")) then begin
               let stored = List.map (fun (e : entity) -> e.id) (Ldb.ref_ents source "block/refs") in
               let rebuilt = Outliner_pipeline.db_rebuild_block_refs db source () in
               let txid = match Ldb.value source "block/tx-id" with Some v -> (match v with Int64 n -> Int64.to_string n | _ -> "other") | None -> "none" in
               add_mismatch c "%s: asset %S is missing from block/refs (asset-id=%d tx-id=%s stored=[%s] rebuilt=[%s])" label reference.target asset_e.id txid
                 (String.concat "," (List.map string_of_int stored))
                 (String.concat "," (List.map string_of_int rebuilt))
             end
       end);
  1

let compare_page_order c ~(page_label : string) ~(page_entity : entity)
    ~(entities : (string, entity) Hashtbl.t) (blocks : Graph_corpus.block list) : unit =
  let groups = Hashtbl.create 17 in
  List.iter
    (fun (block : Graph_corpus.block) ->
      let key = Option.value ~default:"" block.parent_id in
      let prior = Option.value ~default:[] (Hashtbl.find_opt groups key) in
      Hashtbl.replace groups key (prior @ [ block ]))
    blocks;
  Hashtbl.iter
    (fun parent_id siblings ->
      let parent_entity =
        if parent_id = "" then Some page_entity
        else Hashtbl.find_opt entities parent_id
      in
      match parent_entity with
      | None -> ()
      | Some parent ->
          let expected =
            List.sort (fun (a : Graph_corpus.block) b -> compare a.order b.order) siblings
            |> List.filter_map (fun (block : Graph_corpus.block) ->
                   match Hashtbl.find_opt entities block.id with
                   | Some e -> entity_uuid e
                   | None -> None)
          in
          let expected_set = List.sort_uniq String.compare expected in
          let actual =
            Ldb.sort_by_order (Ldb.ref_ents parent "block/_parent")
            |> List.filter_map entity_uuid
            |> List.filter (fun uuid -> List.mem uuid expected_set)
          in
          if actual <> expected then
            add_mismatch c
              "%s: sibling order mismatch under %s; expected [%s], got [%s]"
              page_label
              (if parent_id = "" then "page" else parent_id)
              (String.concat "," expected) (String.concat "," actual))
    groups

let compare_graph (db : db) (graph : Graph_corpus.graph) : comparison =
  let c = { c_rev_mismatches = []; c_count = 0 } in
  let cfg = graph.Graph_corpus.config in
  let checked_pages = ref 0 in
  let checked_blocks = ref 0 in
  let checked_properties = ref 0 in
  let checked_references = ref 0 in
  let page_title_groups = Hashtbl.create 31 in
  List.iter
    (fun (page : Graph_corpus.page) ->
      let key = lowercase page.title in
      let prior = Option.value ~default:[] (Hashtbl.find_opt page_title_groups key) in
      Hashtbl.replace page_title_groups key (prior @ [ page ]))
    graph.pages;
  let comparable_page_properties (page : Graph_corpus.page) =
    match Option.value ~default:[] (Hashtbl.find_opt page_title_groups (lowercase page.title)) with
    | [ _ ] | [] -> page.properties
    | duplicates ->
        List.filter
          (fun (name, expected) ->
            List.for_all
              (fun (other : Graph_corpus.page) ->
                match List.assoc_opt name other.properties with
                | Some other_expected -> other_expected = expected
                | None -> false)
              duplicates)
          page.properties
  in
  let alias_owners = Hashtbl.create 31 in
  List.iter
    (fun (page : Graph_corpus.page) ->
      List.iter
        (fun alias ->
          let key = lowercase alias in
          let prior = Option.value ~default:[] (Hashtbl.find_opt alias_owners key) in
          Hashtbl.replace alias_owners key (page.title :: prior))
        page.aliases)
    graph.pages;
  List.iter
    (fun (page : Graph_corpus.page) ->
      let label = Printf.sprintf "page %S (%s)" page.title page.file in
      let page_entity =
        if page.journal then
          match page.journal_day with
          | Some day -> Db_test_util.find_journal_by_journal_day db day
          | None -> None
        else find_imported_page db page.title
      in
      match page_entity with
      | None -> add_mismatch c "%s: page entity is missing" label
      | Some page_e ->
          incr checked_pages;
          if page.journal then
            (match page.journal_day, Ldb.int_value page_e "block/journal-day" with
             | Some expected, Some actual when expected = actual -> ()
             | _ -> add_mismatch c "%s: wrong or missing block/journal-day" label);
          checked_properties :=
            !checked_properties
            + check_properties c db ~owner:label page_e (comparable_page_properties page);
          List.iter
            (fun alias ->
              let owners =
                Option.value ~default:[] (Hashtbl.find_opt alias_owners (lowercase alias))
              in
              match find_imported_page db alias with
              | None ->
                  add_mismatch c "%s: alias %S did not create an alias page" label alias
              | Some _ ->
                  let attached_here =
                    List.exists (ref_has_title alias) (Ldb.ref_ents page_e "block/alias")
                  in
                  if List.length owners = 1 && not attached_here then
                    add_mismatch c "%s: unique alias %S is not attached to its declaring page"
                      label alias
                  else if List.length owners > 1 then begin
                    let attached_anywhere =
                      List.exists
                        (fun owner_title ->
                          match find_page_exact db owner_title with
                          | Some owner ->
                              List.exists (ref_has_title alias)
                                (Ldb.ref_ents owner "block/alias")
                          | None -> false)
                        owners
                    in
                    if not attached_anywhere then
                      add_mismatch c "%s: contested alias %S is not attached to any declaring page"
                        label alias
                  end)
            page.aliases;
          let entities = Hashtbl.create 31 in
          List.iteri
            (fun block_index (block : Graph_corpus.block) ->
              let block_label = Printf.sprintf "%s block %s" label block.id in
              match block_lookup cfg db page block_index block with
              | None ->
                  add_mismatch c "%s: block entity is missing (uuid_declared=%b)"
                    block_label block.uuid_declared
              | Some block_e ->
                  Hashtbl.replace entities block.id block_e;
                  incr checked_blocks;
                  (match block.uuid_declared, block.uuid, entity_uuid block_e with
                   | true, Some expected, Some actual when expected = actual -> ()
                   | true, Some expected, actual ->
                       add_mismatch c "%s: uuid mismatch; expected %s got %s" block_label expected
                         (Option.value ~default:"<none>" actual)
                   | _ -> ());
                  title_retains_base c ~label:block_label
                    ~base:(Graph_corpus.base_title cfg page.index block_index)
                    block_e;
                  (match Ldb.ref_ent block_e "block/page" with
                   | Some actual_page when actual_page.id = page_e.id -> ()
                   | Some actual_page ->
                       add_mismatch c "%s: attached to wrong block/page %s" block_label
                         (page_key actual_page)
                   | None -> add_mismatch c "%s: missing block/page" block_label);
                  (match block.parent_id with
                   | None ->
                       (match Ldb.ref_ent block_e "block/parent" with
                        | Some parent when parent.id = page_e.id -> ()
                        | Some parent ->
                            add_mismatch c "%s: top-level block parent is %s instead of the page"
                              block_label (page_key parent)
                        | None -> add_mismatch c "%s: top-level block has no parent" block_label)
                   | Some parent_id ->
                       (match Hashtbl.find_opt entities parent_id with
                        | Some expected_parent ->
                            (match Ldb.ref_ent block_e "block/parent" with
                             | Some parent when parent.id = expected_parent.id -> ()
                             | Some parent ->
                                 add_mismatch c "%s: parent is entity %d, expected %s/entity %d"
                                   block_label parent.id parent_id expected_parent.id
                             | None -> add_mismatch c "%s: missing parent" block_label)
                        | None -> ()));
                  checked_properties :=
                    !checked_properties
                    + check_properties c db ~owner:block_label block_e block.properties;
                  List.iter
                    (fun reference ->
                      checked_references :=
                        !checked_references
                        + compare_reference c db ~label:block_label ~graph ~page_format:page.format block_e reference)
                    block.references)
            page.blocks;
          compare_page_order c ~page_label:label ~page_entity:page_e ~entities page.blocks)
    graph.pages;
  { mismatches = List.rev c.c_rev_mismatches
  ; mismatch_count = c.c_count
  ; checked_pages = !checked_pages
  ; checked_blocks = !checked_blocks
  ; checked_properties = !checked_properties
  ; checked_references = !checked_references
  }

let comparison_summary (r : comparison) : string =
  Printf.sprintf
    "%d mismatches (%d pages, %d blocks, %d properties, %d references checked)\n%s"
    r.mismatch_count r.checked_pages r.checked_blocks r.checked_properties
    r.checked_references
    (String.concat "\n" (List.filteri (fun i _ -> i < 30) r.mismatches))

(* Stable semantic fingerprint used for repeat-import determinism. Entity
   ids, tx ids and generated uuids are deliberately excluded. The page tree
   encoding itself captures parent and order. *)
let rec canonical_value db depth (v : value) : string =
  if depth > 4 then "..." else
  match v with
  | Ref id ->
      (match Ldb.ent_of_id db id with
       | Some e ->
           (match Ldb.ident_of e with
            | Some ident -> "ident:" ^ ident
            | None ->
                (match Ldb.int_value e "block/journal-day" with
                 | Some day -> "journal:" ^ string_of_int day
                 | None ->
                     (match display_title e with
                      | "" -> "entity:#" ^ string_of_int id
                      | title -> "entity:" ^ title)))
       | None -> "missing:#" ^ string_of_int id)
  | Vector vs | List vs | Set vs ->
      let rendered = List.map (canonical_value db (depth + 1)) vs |> List.sort String.compare in
      "[" ^ String.concat "," rendered ^ "]"
  | Map kvs ->
      let rendered =
        List.filter_map
          (fun (k, v) ->
            match k with
            | Keyword key | String key -> Some (key ^ "=" ^ canonical_value db (depth + 1) v)
            | _ -> None)
          kvs
        |> List.sort String.compare
      in
      "{" ^ String.concat "," rendered ^ "}"
  | String s -> Printf.sprintf "%S" s
  | Int64 n -> Int64.to_string n
  | Float f -> Printf.sprintf "%g" f
  | Bool b -> string_of_bool b
  | Keyword k -> ":" ^ k
  | Uuid u -> "uuid:" ^ u
  | Instant ms -> Int64.to_string ms
  | Nil -> "nil"
  | Tuple _ -> "<tuple>"
  | _ -> "<value>"

let canonical_properties (e : entity) : string =
  Db_property.properties_of_entity e
  |> List.filter_map (fun (attr, tv) ->
         let values =
           match tv with
           | One_value v -> [ v ]
           | Many_values vs -> vs
           | One_entity _ | Many_entities _ -> []
         in
         if values = [] then None
         else
           Some
             (attr ^ "="
              ^ (List.map (canonical_value e.db 0) values |> List.sort String.compare
                 |> String.concat ",")))
  |> List.sort String.compare
  |> String.concat ";"

let uuid_like_text s =
  if String.length s <> 36 then false
  else
    try
      for i = 0 to 35 do
        match i with
        | 8 | 13 | 18 | 23 -> if s.[i] <> '-' then raise Exit
        | _ ->
            (match s.[i] with
             | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> ()
             | _ -> raise Exit)
      done;
      true
    with Exit -> false

let rec semantic_title db depth text =
  if depth <= 0 then text
  else
    let buf = Buffer.create (String.length text) in
    let rec loop pos =
      match find_sub_from text "[[" pos with
      | None ->
          if pos < String.length text then
            Buffer.add_substring buf text pos (String.length text - pos)
      | Some open_i ->
          Buffer.add_substring buf text pos (open_i - pos);
          (match find_sub_from text "]]" (open_i + 2) with
           | None ->
               Buffer.add_substring buf text open_i (String.length text - open_i)
           | Some close_i ->
               let inner = String.sub text (open_i + 2) (close_i - open_i - 2) in
               let replacement =
                 if uuid_like_text inner then
                   match lookup_block_uuid db inner with
                   | Some target ->
                       let target_title = display_title target in
                       if target_title = "" then None
                       else Some ("[[" ^ semantic_title db (depth - 1) target_title ^ "]]")
                   | None -> None
                 else None
               in
               (match replacement with
                | Some r -> Buffer.add_string buf r
                | None ->
                    Buffer.add_substring buf text open_i (close_i + 2 - open_i));
               loop (close_i + 2))
    in
    loop 0;
    Buffer.contents buf

let canonical_ref_key db (e : entity) : string =
  match Ldb.ident_of e with
  | Some ident -> "ident:" ^ ident
  | None ->
      (match Ldb.int_value e "block/journal-day" with
       | Some day -> "journal:" ^ string_of_int day
       | None ->
           (match display_title e with
            | "" -> "entity:#" ^ string_of_int e.id
            | title -> "entity:" ^ semantic_title db 3 title))

let canonical_refs (e : entity) : string =
  Ldb.ref_ents e "block/refs"
  |> List.map (canonical_ref_key e.db)
  |> List.sort_uniq String.compare
  |> String.concat ","

let content_children (e : entity) : entity list =
  let children =
    List.filter
      (fun child ->
        Option.is_none (Ldb.value child "logseq.property/created-from-property"))
      (Ldb.ref_ents e "block/_parent")
  in
  let child_pages, blocks = List.partition Ldb.is_page children in
  let child_pages =
    List.sort
      (fun a b -> String.compare (page_key a ^ display_title a) (page_key b ^ display_title b))
      child_pages
  in
  child_pages @ Ldb.sort_by_order blocks

let snapshot (db : db) : string =
  let buf = Buffer.create 16384 in
  let collect_tagged ident =
    match Datascript.entity db (Ident ident) with
    | None -> []
    | Some tag ->
        datoms db Avet ~a:"block/tags" ~v:(Ref tag.id) ()
        |> Seq.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
        |> List.of_seq
  in
  let pages =
    collect_tagged "logseq.class/Page" @ collect_tagged "logseq.class/Journal"
    |> List.filter (fun e ->
           not (Ldb.is_class e || Ldb.is_property e || Ldb.built_in e || Ldb.recycled e))
    |> List.sort_uniq (fun a b -> compare a.id b.id)
    |> List.sort (fun a b -> String.compare (page_key a) (page_key b))
  in
  let rec emit_block depth (block : entity) =
    if depth <= 16 then begin
      Buffer.add_string buf (String.make depth '\t');
      Buffer.add_string buf "B|";
      Buffer.add_string buf (semantic_title db 3 (display_title block));
      Buffer.add_string buf "|props:";
      Buffer.add_string buf (canonical_properties block);
      Buffer.add_string buf "|tags:";
      Buffer.add_string buf
        (Ldb.ref_ents block "block/tags"
         |> List.filter_map Ldb.ident_of
         |> List.sort String.compare |> String.concat ",");
      Buffer.add_string buf "|refs:";
      Buffer.add_string buf (canonical_refs block);
      Buffer.add_char buf '\n';
      List.iter (emit_block (depth + 1)) (content_children block)
    end
  in
  List.iter
    (fun page ->
      Buffer.add_string buf "P|";
      Buffer.add_string buf (page_key page);
      Buffer.add_string buf "|title:";
      Buffer.add_string buf (display_title page);
      Buffer.add_string buf "|props:";
      Buffer.add_string buf (canonical_properties page);
      Buffer.add_string buf "|aliases:";
      Buffer.add_string buf
        (Ldb.ref_ents page "block/alias"
         |> List.filter_map entity_title
         |> List.sort String.compare |> String.concat ",");
      Buffer.add_string buf "|refs:";
      Buffer.add_string buf (canonical_refs page);
      Buffer.add_char buf '\n';
      List.iter (emit_block 1) (content_children page))
    pages;
  Buffer.contents buf
