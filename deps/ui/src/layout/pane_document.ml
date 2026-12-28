(* The document of a pane: a page, or a block with its children. *)

open Promise_ext

type kind = Page | Block

type t =
  { kind : kind
  ; uuid : string option
  ; title : string
  ; blocks : Model.block list
  ; page : Model.page option
  }

let of_page (page : Model.page) =
  { kind = Page
  ; uuid = page.page_uuid
  ; title = page.page_title
  ; blocks = page.page_blocks
  ; page = Some page
  }

(* Panes do not follow the route. Opening one often changes it, and that must
   not discard the blocks as stale. *)
(* Other panes keep their folded blocks. *)
let merge_folds ~current folded =
  Outliner_ops.merge_collapsed ~current folded Editor_state.String_set.empty

let fetch_blocks (page : Model.page) =
  let repo = Runtime.repo () in
  let current () = Runtime.repo () = repo in
  let* blocks = Outliner_ops.fetch_page_blocks_for ~current ~publish_collapsed:merge_folds
      repo page in
  Js.Promise.resolve
    { page with Model.page_blocks = Model.merge_blocks page.page_blocks blocks }

let load_page repo target =
  let* info =
    Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo) (Wire.page_ref target) in
  match Decode.page_of_summary info with
  | None -> Js.Promise.resolve None
  | Some page ->
      let* page = fetch_blocks page in
      Js.Promise.resolve (Some (of_page page))

let load_block repo uuid =
  (* A pane always shows the children of its root, also when it is folded. *)
  let* wire =
    Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
      (Wire.Array
         [ Wire.Map
             [ Wire.String "id", Wire.Uuid uuid
             ; Wire.String "opts", Wire.Map
                 [ Wire.Keyword "children?", Wire.Bool true
                 ; Wire.Keyword "include-collapsed-children?", Wire.Bool true ] ] ]) in
  match Wire.elems wire with
  | [ pair ] ->
      let nested = match Decode.nest_get_blocks pair with
        | Some _ as nested -> nested
        | None -> Wire.block_of_pair pair in
      (match nested with
       | Some (Wire.Map _ as wire) ->
           let block = Decode.block_of_wire wire in
           let current () = Runtime.repo () = repo in
           let folded = ref Editor_state.String_set.empty in
           let* blocks = Outliner_ops.fill_embed_children ~current repo
               (Option.to_list block.Model.block_db_id) folded [ block ] in
           let* blocks = Outliner_ops.resolve_block_tags_for (Some repo) blocks in
           merge_folds ~current !folded;
           Js.Promise.resolve
             (Some { kind = Block; uuid = Some uuid; title = block.block_title
                   ; blocks; page = None })
       | _ -> Js.Promise.resolve None)
  | _ -> Js.Promise.resolve None

(* pull of the entity; a "page" is tagged logseq.class/* — blocks have a
   :block/page ref back to their page. *)
let pull_entity repo uuid : Wire.t Js.Promise.t =
  Runtime.invoke3 "thread-api/pull" (Wire.String repo)
    (Wire.String
       "[:block/uuid :block/title :block/name :db/id :block/page {:block/tags [:db/ident]}]")
    (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ])

let is_page_entity w =
  let class_tagged =
    match Wire.get w "block/tags" with
    | Some tags ->
        List.exists
          (fun tg ->
            match Wire.map_get_string tg "db/ident" with
            | Some id ->
                String.length id > 13
                && String.sub id 0 13 = "logseq.class/"
            | None -> false)
          (Wire.elems tags)
    | None -> false
  in
  class_tagged
  || (Wire.get w "block/page" = None
      && Wire.map_get_string w "block/name" <> None)

(* A page and a block share one address. *)
let load repo target =
  if not (Wire.is_canonical_uuid_string target) then load_page repo target
  else
    let* entity = pull_entity repo target in
    match entity with
    | Wire.Map _ when not (is_page_entity entity) -> load_block repo target
    | _ -> load_page repo target

let refresh repo document =
  let* fresh = match document.kind, document.uuid with
    | Page, Some uuid -> load_page repo uuid
    | Page, None -> load_page repo document.title
    | Block, Some uuid -> load_block repo uuid
    | Block, None -> invalid_arg "A block document needs its UUID" in
  Js.Promise.resolve (Option.value fresh ~default:document)

(* The outline receives its rows on their own signal. *)
let same_frame a b =
  let frame document =
    { document with blocks = []
    ; page = Option.map (fun page -> { page with Model.page_blocks = [] }) document.page } in
  a == b || frame a = frame b

let affected_by affected =
  if Page_navigation.page_set_hits affected then Fun.const true
  else begin
    let changed = Hashtbl.create (List.length affected) in
    List.iter (function
      | Wire.Array [ Wire.Keyword ("entity" | "children"); Wire.Uuid uuid ] ->
          Hashtbl.replace changed uuid ()
      | _ -> ()) affected;
    let hit = Hashtbl.mem changed in
    let rec block_hits (block : Model.block) =
      Option.exists hit block.block_uuid || List.exists block_hits block.block_children
      || List.exists block_hits block.block_embed_children in
    fun document ->
      Hashtbl.length changed > 0
      && (Option.exists hit document.uuid || List.exists block_hits document.blocks)
  end
