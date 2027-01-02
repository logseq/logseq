(* The document of a pane: a page, or a block with its children. *)

open Promise_ext

type kind = Page | Block

type t =
  { kind : kind
  ; uuid : string option
  ; title : string
  ; blocks : Model.block list
  ; page : Model.page
  }

let of_page (page : Model.page) =
  { kind = Page
  ; uuid = page.page_uuid
  ; title = page.page_title
  ; blocks = page.page_blocks
  ; page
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

let page_of_info info =
  match Decode.page_of_summary info with
  | None -> Js.Promise.resolve None
  | Some page ->
      let* page = fetch_blocks page in
      Js.Promise.resolve (Some (of_page page))

let load_page repo target =
  let* info =
    Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo) (Wire.page_ref target) in
  page_of_info info

let load_block repo uuid =
  let current () = Runtime.repo () = repo in
  let* page = Router.fetch_block_zoom ~current ~source_repo:repo ~publish_collapsed:merge_folds uuid in
  Js.Promise.resolve (Option.map (fun page -> { (of_page page) with kind = Block }) page)

let load repo target =
  if not (Wire.is_canonical_uuid_string target) then load_page repo target
  else
    let* info =
      Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo) (Wire.Uuid target) in
    match Wire.map_get_uuid info "block-page-uuid" with
    | Some parent when parent <> target -> load_block repo target
    | _ -> page_of_info info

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
    ; page = { document.page with Model.page_blocks = [] } } in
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
      && (Option.exists hit document.uuid || List.exists block_hits document.blocks
          || List.exists block_hits document.page.page_parents)
  end
