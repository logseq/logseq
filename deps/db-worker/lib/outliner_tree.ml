(* logseq.outliner.tree — vec-tree construction over pulled block
   maps (subset: blocks->vec-tree / blocks->vec-tree-data). *)

open Datascript


let pulled_parent_id (p : pulled_entity) : entity_id option =
  match List.assoc_opt (Keyword "block/parent") p.pulled_attrs with
  | Some (Pulled_entity par) -> Some par.pulled_id
  | Some (Pulled_scalar (Ref id)) -> Some id
  | Some (Pulled_scalar (Int64 id)) -> Some (Datascript.Util.int64_to_int_exn "entity id" id)
  | _ -> None

let pulled_order (p : pulled_entity) : string option =
  match List.assoc_opt (Keyword "block/order") p.pulled_attrs with
  | Some (Pulled_scalar (String s)) -> Some s
  | _ -> None

let pulled_uuid (p : pulled_entity) : string =
  match List.assoc_opt (Keyword "block/uuid") p.pulled_attrs with
  | Some (Pulled_scalar (Uuid u)) | Some (Pulled_scalar (String u)) -> u
  | _ -> ""

(* Read each order key once, even on a page with thousands of siblings. *)
let sort_children = function
  | ([] | [_]) as children -> children
  | children ->
      let compare = Ldb.compare_block_order ~order_of:fst
          ~uuid_of:(fun (_, block) -> pulled_uuid block) in
      List.map (fun block -> pulled_order block, block) children
      |> List.stable_sort compare
      |> List.map snd

let assoc_wire k v pairs = (Wire.keyword k, v) :: pairs

(* block.temp/reactions — raw reaction entity maps, same shape the
   get-blocks render-data path emits (cljs components/query pull it via
   subscription; the page tree pull [*] does not cover reverse refs) *)
let reaction_selector =
  "[:db/id :block/uuid :logseq.property.reaction/emoji-id \
   {:logseq.property/created-by-ref [:db/id :block/uuid :block/title]}]"

let block_reactions db (block_id : entity_id) : Wire.t =
  (* cljs resolves :_target through entity-attr -search, which never
     requires :db/index; reaction/target is not indexed in the fixed
     schema, so go through reverse_attr_values (Avet when accessible,
     bounded Aevt seek otherwise). *)
  Wire.Array
    (Ldb.reverse_attr_values db block_id
       (reverse_ref "logseq.property.reaction/target")
    |> List.filter_map (function Ref id -> Some id | _ -> None)
    |> List.map (fun id ->
           match Ds_timed.pull_string ~caller:__FUNCTION__ db reaction_selector (Entity_id id) with
           | Some p -> Ds_wire.transit_of_pulled p
           | None -> Wire.Nil))

(* otree/blocks->vec-tree-data — recursive :block/children assembly on
   pulled maps; emits transit-ready wire maps. cljs opt
   :keep-block-tx-id? keeps :block/tx-id on each emitted map
   (default drops it). *)
let vec_tree_data ?(projected = false) ~(include_root : bool) ?(keep_block_tx_id = false) ?ref_summary
    ~(db : db) ~(root : pulled_entity option) ~(root_id : entity_id)
    (blocks : pulled_entity list) : Wire.t list =
  let summarize = Option.value ref_summary ~default:(Plain_value.ref_value_summary db) in
  let authors = Hashtbl.create 8 in
  let author_wire id =
    match Hashtbl.find_opt authors id with
    | Some author -> author
    | None ->
        let author = Option.map Ds_wire.transit_of_pulled (Ds_timed.pull_string ~caller:__FUNCTION__ db
            "[:db/id :block/uuid :block/title :logseq.property.user/avatar]" (Entity_id id)) in
        Hashtbl.add authors id author;
        author
  in
  (* Child maps get their canonical parent below. Do not serialize the
     wildcard pull's parent a second time. Keep the root's own parent. *)
  let block_fields ~root pairs =
    List.filter (function
      | Wire.Keyword "block/tx-id", _ -> keep_block_tx_id
      | Wire.Keyword "block/parent", _ -> root
      | _ -> true) pairs
  in
  (* the [*] pull emits :block/tags/:block/refs entries as bare {db/id}
     stubs; the UI reads tag ident/title/icon off the entity reactively in
     cljs, so expand each ref to the shared ref summary *)
  let expand_tags pairs =
    List.map
      (fun (k, v) ->
        match (k, v) with
        | ( Wire.Keyword ("block/tags" | "block/refs")
          , (Wire.Set xs | Wire.List xs | Wire.Array xs) ) ->
            ( k
            , Wire.List
                (List.map
                   (fun t ->
                     match t with
                     | Wire.Map _ -> (
                         match
                           (match t with Wire.Map ps -> ps | _ -> [])
                           |> List.assoc_opt (Wire.keyword "db/id")
                         with
                         | Some (Wire.Int id) ->
                             summarize id
                         | Some (Wire.Int64 id) ->
                             summarize
                               (Datascript.Util.int64_to_int_exn
                                  "block/tags db/id" id)
                         | _ -> t)
                     | _ -> t)
                   xs) )
        | Wire.Keyword "logseq.property/created-by-ref", Wire.Map author ->
            let id = match List.assoc_opt (Wire.keyword "db/id") author with
              | Some (Wire.Int id) -> Some id
              | Some (Wire.Int64 id) ->
                  Some (Datascript.Util.int64_to_int_exn "comment author db/id" id)
              | _ -> None in
            (match id with
             | Some id -> k, Option.value (author_wire id) ~default:v
             | None -> k, v)
        | _ -> (k, v))
      pairs
  in
  let parent_children : (entity_id, pulled_entity list) Hashtbl.t =
    Hashtbl.create 64
  in
  List.iter
    (fun b ->
      match pulled_parent_id b with
      | Some parent ->
          Hashtbl.replace parent_children parent
            (b :: Option.value
                   (Hashtbl.find_opt parent_children parent)
                   ~default:[])
      | None -> ())
    blocks;
  let sorted_children parent =
    match Hashtbl.find_opt parent_children parent with
    | Some cs -> sort_children cs
    | None -> []
  in
  let rec block_wire (m : pulled_entity) (parent : entity_id) (level : int)
      : Wire.t =
    let children = children_of m.pulled_id (level + 1) in
    if projected then
      let block = Ds_wire.transit_of_pulled m in
      if children = [] then block
      else Cljs_map.assoc block "block/children" (Wire.Array children)
    else
    let pairs =
      match Ds_wire.transit_of_pulled m with
      | Wire.Map pairs -> block_fields ~root:false pairs
      | _ -> []
    in
    Wire.Map
      (pairs |> expand_tags
       |> assoc_wire "block/level" (Wire.Int level)
       |> assoc_wire "block/children" (Wire.List children)
       |> assoc_wire "block.temp/reactions"
            (block_reactions db m.pulled_id)
       |> assoc_wire "block/parent"
            (Wire.Map [ (Wire.keyword "db/id", Wire.Int parent) ]))
  and children_of (parent : entity_id) (level : int) : Wire.t list =
    List.map (fun m -> block_wire m parent level) (sorted_children parent)
  in
  let children = children_of root_id 1 in
  if include_root then
    match root with
    | Some root_p ->
        let pairs =
          match Ds_wire.transit_of_pulled root_p with
          | Wire.Map pairs -> block_fields ~root:true pairs
          | _ -> []
        in
        [ Wire.Map
            (assoc_wire "block/children" (Wire.List children)
               (expand_tags pairs)) ]
    | None -> []
  else children

let starts_with prefix s =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

(* pull [*] encodes ref values as bare {:db/id} stubs, while the cljs UI
   reads them live via pu/lookup on the entity. Expand stubs under
   property attrs into ref_value_summary maps so the wire carries the
   value's title/ident/icon — what the UI actually renders. *)
let is_property_key (k : Wire.t) : bool =
  match k with
  | Wire.Keyword s ->
      starts_with "logseq.property/" s || starts_with "user.property/" s
  | _ -> false

(* cljs update-block-content: stored titles keep [[uuid]] id-refs and
   the UI resolves them through :block/refs when rendering — converted
   here so the wire carries the title the UI displays. Keep tags
   with bracket characters in ID form so the editor can resolve them
   without confusing the label with reference delimiters. *)
let expand_page_refs ~summarize (db : db) (ws : Wire.t list) : Wire.t list =
  let convert (id : entity_id) (title : string) =
    if not (String.contains title '[' && Regexp.test Db_content.id_ref_re title) then title
    else
      match Ldb.ent_of_id db id with
      | None -> title
      | Some e ->
          Db_content.renderer_title_refs title
            (Ldb.ref_ents e "block/refs")
  in
  let rec go (w : Wire.t) : Wire.t =
    match w with
    | Wire.Map pairs ->
        let id =
          match List.assoc_opt (Wire.Keyword "db/id") pairs with
          | Some (Wire.Int i) -> Some i
          | _ -> None
        in
        Wire.Map
          (List.map
             (fun (k, v) ->
               match k, v, id with
               | Wire.Keyword "block/title", Wire.String t, Some id ->
                   (k, Wire.String (convert id t))
               | _, Wire.Map [Wire.Keyword "db/id", Wire.Int ref_id], _ when is_property_key k ->
                   (k, summarize ref_id)
               | _ -> (k, go v))
             pairs)
    | Wire.List xs -> Wire.List (List.map go xs)
    | Wire.Array xs -> Wire.Array (List.map go xs)
    | Wire.Set xs -> Wire.Set (List.map go xs)
    | _ -> w
  in
  List.map go ws

(* otree/blocks->vec-tree for the page-root call shape used by
   :thread-api/get-page-blocks-tree — the cljs impl routes through
   get-root-and-page which, for a numeric page eid, yields
   include-root? = (not page?) — false here since callers pass a
   page. *)
let page_blocks_vec_tree (db : db) (blocks : pulled_entity list)
    (page : entity) : Wire.t list =
  (* cljs get-root-and-page: include-root? = (not page?) — a block entity
     (e.g. #/page/<block-uuid>) renders itself as the root row while a
     real page shows only its children *)
  let include_root = not (Ldb.is_page page) in
  let root =
    if include_root then
      List.find_opt (fun p -> p.pulled_id = page.id) blocks
    else None
  in
  let summaries = Hashtbl.create 32 in
  let ref_summary id =
    match Hashtbl.find_opt summaries id with
    | Some summary -> summary
    | None ->
        let summary = Plain_value.ref_value_summary db id in
        Hashtbl.add summaries id summary;
        summary
  in
  vec_tree_data ~include_root ~ref_summary ~db ~root ~root_id:page.id blocks
  |> expand_page_refs ~summarize:ref_summary db

(* A recent route can reuse its tree for the exact same database snapshot.
   Reference titles and reaction maps are part of the tree, so any graph
   transaction invalidates these entries, even if it touched another page. *)
type page_window =
  { snapshot : db
  ; mutable trees : (entity_id * Wire.t) list
  ; mutable properties : Render_snapshot.batch_cache option }

let page_tree_cache : page_window option ref = ref None

let clear_page_tree_cache () = page_tree_cache := None

let cached_page_tree (db : db) page_id build =
  let window = match !page_tree_cache with
    | Some window when window.snapshot == db -> window
    | _ -> { snapshot = db; trees = []; properties = None } in
  match List.assoc_opt page_id window.trees with
  | Some tree -> tree
  | None ->
      let tree = build () in
      window.trees <- (page_id, tree) :: List.take 7 window.trees;
      page_tree_cache := Some window;
      tree

(* Adjacent rows often arrive in separate batches with identical class
   definitions. Only reuse metadata within the existing page snapshot.
   Drop row values between requests and discard oversized schema batches. *)
let with_property_cache db render =
  match !page_tree_cache with
  | Some window when window.snapshot == db ->
      let cache = match window.properties with
        | Some cache -> cache
        | None -> Render_snapshot.new_batch_cache () in
      window.properties <- None;
      let result = render cache in
      Plain_value.reset_plain_ref_values cache.plain_property_refs;
      let entries = Hashtbl.length cache.ident_entity
        + Hashtbl.length cache.classes_props
        + Hashtbl.length cache.tag_ident_value
        + Hashtbl.length cache.positioned_meta
        + Hashtbl.length cache.display_property_maps
        + Hashtbl.length cache.display_property_policies
        + Hashtbl.length cache.entity_ident
        + Hashtbl.length cache.sort_keys
        + Hashtbl.length cache.tag_class_page
        + Hashtbl.length cache.attr_schema
        + Hashtbl.length cache.entity_by_id
        + Hashtbl.length cache.recycled_status
        + Hashtbl.length cache.many_attrs
        + Hashtbl.fold
            (fun _ scan acc ->
              acc
              + List.length scan.Render_snapshot.db_property_datoms
              + List.length scan.Render_snapshot.plain_property_datoms)
            cache.direct_property_scans 0
        + Hashtbl.length (cache.plain_property_refs.Plain_value.ref_attrs) in
      if entries <= 512 then
        window.properties <- Some cache;
      result
  | _ ->
      clear_page_tree_cache ();
      render (Render_snapshot.new_batch_cache ())
