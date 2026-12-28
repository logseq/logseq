(* App model — immutable snapshot consumed by the LUI view. *)

type route =
  | Home (* today's journal, or default-home config page *)
  | Page of string (* name or uuid *)
  | Page_block of string * string (* page name/uuid, heading route name *)
  | Block_zoom of string
  | Journals
  | Library
  | All_pages
  | All_graphs
  | Import
  | Bug_report
  | Bug_report_clipboard
  | Settings
  | Plugins (* cljs /plugins — plugins marketplace page *)
  | Login (* cljs /login — user login page *)
  | File of string (* cljs /file/:path — raw file editor (config.edn etc.) *)
  | Plugin_page of string (* webview-island plugin surface, #/plugin/<id> *)
  | Not_found of string

type icon = Node_icon.t =
  { icon_kind : string
  ; icon_id : string
  ; icon_color : string option
  }

type comment_author =
  { author_uuid : string option
  ; author_name : string option
  ; author_avatar : string option
  }

type block =
  { block_uuid : string option
  ; block_db_id : int option
  ; block_title : string
  ; block_ref_count : int
  ; block_level : int
  ; block_tag_ids : int list (* block/tags ref ids from the pull *)
  ; block_tags : string list (* resolved tag titles, for .block-tags *)
  ; block_display_type : string option (* logseq.property.node/display-type *)
  ; block_order_list : string option (* logseq.property/order-list-type *)
  ; block_order_index : int option (* 1-based position among list siblings *)
  ; block_order_marker : string option (* alphabetic or Roman marker from the worker *)
  ; block_order : string option
    (* :block/order fractional key — child-list membership patches from
       worker deltas sort on it (cljs patch-items sort-by (str order)) *)
  ; block_code_lang : string option (* logseq.property.code/lang *)
  ; block_tag_uuids : string list (* aligned with block_tags *)
  ; block_tag_idents : string list (* all classes, including hidden ones *)
  ; block_chip_idents : string list (* visible classes, aligned with block_tags *)
  ; block_tag_db_ids : int list (* aligned with block_tags — chip ctx menu *)
  ; block_page_name : string option (* containing page, for ref rows *)
  ; block_page_uuid : string option (* containing page uuid — ref-group
                                       namespace breadcrumbs resolve the
                                       page's ancestors through it *)
  ; block_reactions : (string * int) list (* emoji-id, count *)
  ; block_reactions_loaded : bool
  ; block_reaction_users : (string * comment_author option) list
  ; block_created_by : comment_author option
  ; block_created_at : float option
  ; block_is_comments_area : bool
  ; block_is_comment : bool
  ; block_comment_targets : int (* live :comments/blocks target count *)
  ; block_comment_target_ids : int list (* db-ids of :comments/blocks refs *)
  ; block_icon : icon option (* logseq.property/icon on the block *)
  ; block_tag_icons : icon list (* logseq.property/icon of each tag *)
  ; block_children : block list
  ; (* db id of a :block/link target — the block renders the linked
       page's blocks instead of its own children *)
    block_link : int option
  ; (* fetched blocks of the linked entity; never written back by
       structure ops (they belong to the source page) *)
    block_embed_children : block list
  ; block_original : (string * string) option (* projected embed's host UUID and scope *)
  ; block_is_page : bool
  ; block_heading : [ `Auto | `Level of int ] option
    (* page-typed outline child (carries block/name; cljs entity/page?) *)
  ; block_default_collapsed : bool
    (* page children render collapsed outside the Library page
       (cljs block-default-collapsed?) — set per containing page view *)
  ; block_asset_type : string option (* logseq.property.asset/type *)
  ; block_asset_url : string option (* logseq.property.asset/external-url *)
  ; block_asset_remote_metadata : bool (* logseq.property.asset/remote-metadata is present *)
  ; block_cover : string option (* logseq.property/cover — uuid of the cover
     asset block (whiteboard previews); the cover is itself an asset so it
     syncs through the same checksum machinery *)
  ; block_asset_width : int option (* logseq.property.asset/width *)
  ; block_asset_height : int option (* logseq.property.asset/height *)
  ; block_asset_resize : int option (* resize-metadata width *)
  ; block_asset_align : string option (* logseq.property.asset/align *)
  ; block_is_query : bool
    (* db/id == parent's logseq.property/query ref — renders the query
       builder instead of plain content (cljs query-block? branch) *)
  ; block_db_collapsable : bool
    (* cljs db-collapsable?: entity carries property keys other than
       internal created-* ones (logseq.property/query etc.) *)
  ; block_has_reactions : bool
    (* block.temp/reactions is present in page-tree wires but is reverse-ref
       data, so property/tag inference must not treat it as collapsable *)
  ; block_ls_type : string option (* logseq.property/ls-type *)
    (* pdf annotation props — on Pdf-annotation child blocks *)
  ; block_hl_type : string option (* logseq.property.pdf/hl-type *)
  ; block_hl_page : int option (* logseq.property.pdf/hl-page *)
  ; block_hl_color : string option (* hl-color closed-value title *)
  ; block_bg_color : string option
    (* logseq.property/background-color — closed-value title *)
  ; block_hl : hl option (* logseq.property.pdf/hl-value *)
  ; block_asset_ref : int option (* logseq.property/asset ref db/id *)
  ; block_hl_image : int option (* logseq.property.pdf/hl-image ref db/id *)
  }

(* pdf hl record — logseq.property.pdf/hl-value map. Scaled positions
   carry pdf-space coords (x1/y1/x2/y2/width/height); vw rects carry
   viewport px (left/top/width/height) — one record shape for both. *)
and hl_rect =
  { hl_x1 : float
  ; hl_y1 : float
  ; hl_x2 : float
  ; hl_y2 : float
  ; hl_w : float
  ; hl_h : float
  }

and hl =
  { hl_id : string option (* annotation block uuid *)
  ; hl_page : int
  ; hl_bounding : hl_rect
  ; hl_rects : hl_rect list
  ; hl_text : string
  ; hl_image : int64 option (* image asset block db/id (or Date.now
                               timestamp while the area crop persists) *)
  ; hl_color : string option
  }

(* cljs pdf-assets/inflate-asset — an open pdf asset *)
type pdf_asset =
  { pdf_key : string (* stable identity source *)
  ; pdf_block_uuid : string option
  ; pdf_block_db_id : int option
  ; pdf_block_external_url : string option
  ; pdf_identity : string (* last 15 chars of key — container id suffix *)
  ; pdf_filename : string
  ; pdf_url : string
  ; pdf_original_path : string
  }

let journal_entity (b : block) =
  List.mem "logseq.class/Journal" b.block_tag_idents

let editable_for_block editable (b : block) =
  editable && not (journal_entity b)


type page =
  { page_title : string
  ; page_navigation_title : string option
  ; page_uuid : string option
  ; page_db_id : int option
  ; page_is_tag : bool
  ; page_is_property : bool
  ; page_icon : icon option (* logseq.property/icon *)
  ; page_journal_day : int option
  ; page_is_library : bool
  ; (* entity predicates used by menu/convert actions:
       internal-page? = tagged with :logseq.class/Page;
       built-in? = :logseq.property/built-in? *)
    page_internal : bool
  ; page_built_in : bool
  ; (* objects.cljs: class-objects "new object" unless the class ident is
       private (worker-computed "add-object?") *)
    page_add_object : bool
  ; page_tags : string list
  ; page_tag_idents : string list (* aligned with page_tags *)
  ; page_tag_uuids : string list (* aligned — chip ctx menu *)
  ; page_tag_db_ids : int list (* aligned with page_tags *)
  ; page_hidden_tag_ids : int list
  ; page_tag_icons : icon list (* ordered by tag entity ID *)
  ; page_blocks : block list
  ; page_outline_pending : bool (* A journal summary has no editable rows yet. *)
  ; page_linked_refs : block list (* linked references, for journal items *)
  ; page_parents : block list (* block-zoom breadcrumb chain, root first *)
  ; page_db_collapsable : bool
    (* cljs db-collapsable? on the page entity — drives the title-row
       fold arrow + data-db-collapsable *)
  ; page_recycled : bool
    (* cljs ldb/recycled? — soft-deleted pages stay on route and show
       :page/moved-to-recycle instead of the outliner *)
  ; page_can_restore : bool
  }

let navigation_title page =
  Option.value page.page_navigation_title ~default:page.page_title

(* Keep explicit icon ownership separate from inherited presentation. *)
let page_node_icon page =
  Node_icon.resolve ~own:page.page_icon ~is_class:page.page_is_tag
    ~is_property:page.page_is_property ~asset_type:None
    ~inherited:page.page_tag_icons ~fallback:None

(* Class objects render in the table, not among the page's ordinary
   direct-child notes. Nested note children keep their own membership. *)
let page_outliner_blocks (page : page) blocks =
  match page.page_is_tag, page.page_db_id with
  | true, Some id ->
      let member (b : block) = List.mem id b.block_tag_ids in
      if List.exists member blocks then List.filter (fun b -> not (member b)) blocks
      else blocks
  | _ -> blocks

type phase =
  | Booting
  | Ready
  | Failed of string

(* rtc-sync-state broadcast projection — the fields the header indicator
   and e2e rtc-tx element need (components/rtc/indicator.cljs) *)
type rtc_user =
  { ru_uuid : string (* user/uuid *)
  ; ru_name : string (* user/name *)
  ; ru_email : string option (* user/email *)
  ; ru_editing_block : string option (* user/editing-block-uuid *)
  }

type rtc_missing_file =
  { rmf_file : string
  ; rmf_asset_type : string option
  ; rmf_block_uuid : string option
  ; rmf_block_title : string option
  }

type rtc =
  { rtc_lock : bool (* ws open *)
  ; rtc_graph_uuid : string option
  ; rtc_ws_state : string
  ; rtc_local_tx : int option
  ; rtc_remote_tx : int option
  ; rtc_pending_local : int (* unpushed-block-update-count *)
  ; rtc_failed_local : int
  ; rtc_pending_asset : int
  ; rtc_pending_server : int
  ; rtc_online_users : rtc_user list (* online-users *)
  ; rtc_missing_files : rtc_missing_file list (* missing-asset-upload-files *)
  }

(* :search/index-build — worker search-index progress pushed through the
   thread-api/search-index-build-progress remoteInvoke (cljs
   persist_db/browser.cljs). Rendered by the header widget *)
type index_build =
  { ib_visible : bool
  ; ib_running : bool
  ; ib_status : string (* "" | "idle" | "running" | "completed" *)
  ; ib_progress : int (* 0-100 *)
  ; ib_repo : string
  ; ib_build_id : string option
  ; ib_notify_repo : string option
  }

(* one decoded search-index-build-progress event *)
type index_progress_event =
  { ip_repo : string
  ; ip_status : string
  ; ip_stage : string (* "search-index" | "vector-index" *)
  ; ip_progress : int
  ; ip_build_id : string option
  }

(* worker :notification broadcast -> toast *)
type toast_code =
  | Code of { code_text : string; code_copy_first : bool }
  | Link of string

type toast =
  { toast_id : int
  ; toast_text : string
  ; toast_code : toast_code option
  ; toast_kind : string (* "success" | "error" | "warning" | ... *)
  ; toast_key : string option (* sdk show_msg key — close_msg targets it *)
  ; toast_duration : int option
  }

type journals_status = Journal_pending | Journal_loaded | Journal_failed

type t =
  { phase : phase
  ; repo : string option
  ; graph_config : Wire.t
  ; route : route
  ; route_page : page option
  ; page_missing : bool (* page/block route resolved to nothing — cljs
                           renders inline (t :page/not-found), keeping
                           the chrome, not the route-level 404 *)
  ; journals : page list
  ; journals_status : journals_status
  ; context_revision : int
  ; page_ref_count : int (* cljs [:block-ref-count page-uuid] — the
                              unfiltered total gating the linked-references
                              section *)
  ; unlinked_exists : bool (* cljs :block-unlinked-ref-exists — gates
                              whether the collapsed section renders at all *)
  ; repos : string list
  ; theme_dark : bool
  ; left_sidebar_open : bool
  ; editing_title : bool
  ; title_edit_click : (float * float) option
  ; page_menu
      : (float * float * float * bool * string option) option
        (* anchor cx/top/bottom, with_app_items, page uuid *)
    (* click position + with_app_items (toolbar dots vs page context
       menu) + the menu page uuid; uuid None = resolve from the current
       route *)
  ; appearance : bool
    (* cljs :ui/toggle-appearance popup anchored to .toolbar-dots-btn *)
  ; toasts : toast list
  ; toast_next : int
  ; unlinked_open : bool
  ; unlinked_blocks : block list
  ; rtc : rtc option
  ; index_build : index_build
  ; (* latest rtc.log/download|upload sub-type activity — the cljs
       *downloading?/*uploading? atoms behind the header
       downloading-detail/uploading-detail buttons *)
    rtc_downloading : bool
  ; rtc_uploading : bool
  ; data_gen : int (* bumped whenever a block/page-bearing field is
                      reassigned — cheap revision for dyn ~equal so
                      block trees are never structurally compared *)
  }

let sidebar_enabled model =
  Wire.get model.graph_config "feature/enable-left-sidebar?" <> Some (Wire.Bool false)

let sidebar_visible model = model.left_sidebar_open && sidebar_enabled model

let flashcards_enabled model =
  Wire.get model.graph_config "feature/enable-flashcards?" <> Some (Wire.Bool false)

let initial =
  { phase = Booting
  ; repo = None
  ; graph_config = Wire.Map []
  ; route = Home
  ; route_page = None
  ; page_missing = false
  ; journals = []
  ; journals_status = Journal_pending
  ; context_revision = 0
  ; page_ref_count = 0
  ; unlinked_exists = false
  ; repos = []
  ; theme_dark = false
  ; left_sidebar_open =
      (* cljs: (boolean (storage/get :ls-left-sidebar-open?)) — nil -> false.
         Raw platform op: Model.initial evaluates at module init, before
         Ui_services is installed. *)
      (match Platform.local_storage_get "ls-left-sidebar-open?" with
       | Some "true" -> true
       | _ -> false)
  ; editing_title = false
  ; title_edit_click = None
  ; page_menu = None
  ; appearance = false
  ; toasts = []
  ; toast_next = 0
  ; unlinked_open = true
  ; unlinked_blocks = []
  ; rtc = None
  ; index_build =
      { ib_visible = false
      ; ib_running = false
      ; ib_status = ""
      ; ib_progress = 0
      ; ib_repo = ""
      ; ib_build_id = None
      ; ib_notify_repo = None
      }
  ; rtc_downloading = false
  ; rtc_uploading = false
  ; data_gen = 0
  }

(* Delta rows may omit their level. Resolve automatic headings only after
   the block has its position in the displayed tree. *)
let heading_level (b : block) =
  match b.block_heading with
  | None -> None
  | Some `Auto -> Some (min 6 (b.block_level + 1))
  | Some (`Level n) -> Some n

let empty_block ~uuid ~title ~is_page : block =
  { block_uuid = Some uuid
  ; block_db_id = None
  ; block_title = title
  ; block_ref_count = 0
  ; block_level = 0
  ; block_tag_ids = []
  ; block_tags = []
  ; block_display_type = None
  ; block_order_list = None
  ; block_order_index = None
  ; block_order_marker = None
  ; block_order = None
  ; block_code_lang = None
  ; block_tag_uuids = []
  ; block_tag_idents = []
  ; block_chip_idents = []
  ; block_tag_db_ids = []
  ; block_page_name = None
  ; block_page_uuid = None
  ; block_reactions = []
  ; block_reactions_loaded = false
  ; block_reaction_users = []
  ; block_created_by = None
  ; block_created_at = None
  ; block_is_comments_area = false
  ; block_is_comment = false
  ; block_comment_targets = 0
  ; block_comment_target_ids = []
  ; block_icon = None
  ; block_tag_icons = []
  ; block_children = []
  ; block_link = None
  ; block_embed_children = []
  ; block_original = None
  ; block_is_page = is_page
  ; block_heading = None
  ; block_default_collapsed = false
  ; block_asset_type = None
  ; block_asset_url = None
  ; block_asset_remote_metadata = false
  ; block_cover = None
  ; block_asset_width = None
  ; block_asset_height = None
  ; block_asset_resize = None
  ; block_asset_align = None
  ; block_is_query = false
  ; block_db_collapsable = false
  ; block_has_reactions = false
  ; block_ls_type = None
  ; block_hl_type = None
  ; block_hl_page = None
  ; block_hl_color = None
  ; block_bg_color = None
  ; block_hl = None
  ; block_asset_ref = None
  ; block_hl_image = None
  }

(* A source can also appear under several links. Update each copy in the
   same publication and retain unrelated records for keyed row comparison.
   Only the linked root belongs under a link, never its new siblings. *)
let map_siblings_where (here : block -> bool) f blocks =
  let rec map_list parent = function
    | [] -> []
    | blocks ->
        let rec walk acc tail = function
          | [] -> List.rev_append acc tail
          | (b :: rest as current) ->
              let children = match b.block_children with
                | [] -> []
                | children -> map_list (Some b) children in
              let embeds = match b.block_embed_children with
                | [root] as roots ->
                    let next = map_list None roots in
                    if next == roots then roots
                    else (match List.find_opt (fun b -> b.block_uuid = root.block_uuid) next with
                      | Some fresh when fresh == root -> roots
                      | Some fresh -> [fresh]
                      | None -> [])
                | roots -> roots in
              if children == b.block_children && embeds == b.block_embed_children then
                walk acc tail rest
              else
                let rec prefix acc = function
                  | (h :: t as remaining) when remaining != current -> prefix (h :: acc) t
                  | _ -> acc in
                let fresh = {b with block_children = children; block_embed_children = embeds} in
                walk (fresh :: prefix acc tail) rest rest
        in
        (* Match the original tree and edit bottom-up so a moved block
           is never visited again at its new depth. *)
        let next = walk [] blocks blocks in
        if List.exists here blocks then f parent next else next
  in
  let next = map_list None blocks in
  if next == blocks then None else Some next

let map_list_where here f = map_siblings_where here (fun _ -> f)

let block_has_uuid uuid block =
  match block.block_uuid with
  | Some id -> String.equal id uuid
  | None -> false

let starts_with_block uuid = function
  | first :: _ -> block_has_uuid uuid first
  | [] -> false

let block_followed_by page ~before uuid =
  let rec after_block = function
    | block :: rest when block_has_uuid uuid block -> Some rest
    | _ :: rest -> after_block rest
    | [] -> None in
  let rec find blocks =
    match after_block blocks with
    | Some _ as found -> found
    | None -> List.find_map (fun block ->
        match find block.block_children with
        | Some _ as found -> found
        | None -> find block.block_embed_children) blocks in
  match find page.page_blocks with
  | Some (next :: _) when block_has_uuid before next -> Some next
  | _ -> None

(* optimistic Enter: retitle the split block and insert the new block as
   its next sibling (or first child when the op expands into children).
   The worker delta stays authoritative — it lands ~100ms later with the
   same uuid and splices the real record over this placeholder *)
type order_marker_style = Decimal | Alphabetic | Roman

let order_marker_style = function
  | None -> Decimal
  | Some marker when marker = String.lowercase_ascii marker -> Alphabetic
  | Some _ -> Roman

let format_order_marker style index =
  match style with
  | Decimal -> None
  | Alphabetic ->
      let rec encode n suffix =
        if n = 0 then suffix
        else
          let n = n - 1 in
          let letter = String.make 1 (Char.chr (Char.code 'a' + n mod 26)) in
          encode (n / 26) (letter ^ suffix) in
      Some (encode index "")
  | Roman ->
      let numerals =
        [1000, "M"; 900, "CM"; 500, "D"; 400, "CD"; 100, "C"; 90, "XC";
         50, "L"; 40, "XL"; 10, "X"; 9, "IX"; 5, "V"; 4, "IV"; 1, "I"] in
      let result = Buffer.create 8 in
      ignore (List.fold_left (fun n (value, symbol) ->
        for _ = 1 to n / value do Buffer.add_string result symbol done;
        n mod value) index numerals);
      Some (Buffer.contents result)

let child_order_marker (parent_type, parent_marker) order_type index =
  if order_type = None || order_type <> parent_type then None
  else
    let style = match order_marker_style parent_marker with
      | Decimal -> Alphabetic | Alphabetic -> Roman | Roman -> Decimal in
    format_order_marker style index

let renumber_siblings ?parent blocks =
  let rec loop previous_type previous_index = function
    | [] -> []
    | (b :: rest as original) ->
        let order_type = b.block_order_list in
        let index =
          if order_type = previous_type then previous_index + 1 else 1 in
        let number = Option.map (fun _ -> index) order_type in
        let marker = match number, parent with
          | None, _ -> None
          | Some index, Some p ->
              child_order_marker (p.block_order_list, p.block_order_marker) order_type index
          | Some _, None -> b.block_order_marker in
        let updated =
          if number = b.block_order_index && marker = b.block_order_marker then b
          else {b with block_order_index = number; block_order_marker = marker} in
        let following = loop order_type index rest in
        if updated == b && following == rest then original else updated :: following
  in
  loop None 0 blocks

let split_insert_blocks ?(above = false) ?(inherit_order_list = false)
    blocks ~uuid ~before ~(new_block : block) ~sibling =
  let edit parent blocks =
    let rec splice preceding = function
      | [] -> blocks
      | block :: rest when block_has_uuid uuid block ->
          let block =
            if block.block_title = before then block
            else {block with block_title = before} in
          let new_block =
            if inherit_order_list then
              let source = if sibling || above then Some block else List.nth_opt block.block_children 0 in
              {new_block with
               block_order_list = Option.bind source (fun b -> b.block_order_list);
               block_order_marker = Option.bind source (fun b -> b.block_order_marker)}
            else new_block in
          let numbered = inherit_order_list && Option.is_some new_block.block_order_list in
          if sibling || above then
            let tail = if above then new_block :: block :: rest else block :: new_block :: rest in
            let updated = List.rev_append preceding tail in
            if numbered then renumber_siblings ?parent updated else updated
          else
            let children = new_block :: block.block_children in
            let children = if numbered then renumber_siblings ~parent:block children else children in
            List.rev_append preceding ({block with block_children = children} :: rest)
      | block :: rest -> splice (block :: preceding) rest
    in
    splice [] blocks
  in
  map_siblings_where (block_has_uuid uuid) edit blocks

let split_insert ?above ?inherit_order_list page ~uuid ~before ~new_block ~sibling =
  Option.map (fun blocks -> { page with page_blocks = blocks })
    (split_insert_blocks ?above ?inherit_order_list page.page_blocks
       ~uuid ~before ~new_block ~sibling)

(* Remove the row from its sibling list and leave unrelated rows intact. *)
let delete_in_blocks ?before (blocks : block list) uuid : block list option =
  let matches = block_has_uuid uuid in
  let removed = ref false in
  let[@tail_mod_cons] rec remove = function
    | [] -> []
    | (b :: rest as blocks) when matches b ->
        let adjacent = match before with
          | None -> true
          | Some next -> starts_with_block next rest in
        if adjacent then (removed := true; rest) else blocks
    | b :: rest -> b :: remove rest
  in
  match map_list_where matches remove blocks with
  | Some blocks when !removed -> Some blocks
  | _ -> None

let delete_block ?before (page : page) uuid : page option =
  Option.map (fun blocks -> {page with page_blocks = blocks})
    (delete_in_blocks ?before page.page_blocks uuid)

(* Move the selected run beneath its previous sibling before worker refresh. *)
let indent_in_blocks (blocks : block list) (uuids : string list) : block list option =
  let sel = List.sort_uniq compare uuids in
  let is_sel b =
    match b.block_uuid with Some u -> List.mem u sel | None -> false
  in
  let changed = ref false in
  let absorb_runs (blocks : block list) : block list =
    let rec loop acc = function
      | b1 :: b2 :: rest when (not (is_sel b1)) && is_sel b2 -> (
          let rec take_run acc = function
            | b :: tl when is_sel b -> take_run (b :: acc) tl
            | l -> List.rev acc, l
          in
          let run, rest' = take_run [ b2 ] rest in
          match b1.block_link with
          | Some _ ->
              (* linked/embed rows are not indent targets *)
              loop (b1 :: acc) (b2 :: rest)
          | None ->
              changed := true;
              loop
                acc
                ({ b1 with
                   block_children = b1.block_children @ run
                 }
                :: rest'))
      | b :: rest -> loop (b :: acc) rest
      | [] -> List.rev acc
    in
    loop [] blocks
  in
  match
    map_list_where is_sel absorb_runs blocks
  with
  | Some blocks' when !changed ->
      Some blocks'
  | _ -> None

let indent_blocks (page : page) (uuids : string list) : page option =
  Option.map (fun blocks -> {page with page_blocks = blocks})
    (indent_in_blocks page.page_blocks uuids)

(* optimistic outdent: lift selected children out of their parent and
   reinsert them after it *)
let outdent_in_blocks ~logical (blocks : block list) (uuids : string list) : block list option =
  let sel = List.sort_uniq compare uuids in
  let is_sel b =
    match b.block_uuid with Some u -> List.mem u sel | None -> false
  in
  let changed = ref false in
  (* outdent = move the selected run to be siblings right after their
     parent, then move the run's former right-siblings under the LAST
     outdented block (cljs/worker get_right_siblings drag). Operates on
     the one siblings list containing the parent *)
  let lift blocks =
    List.concat_map
      (fun b ->
        match List.filter is_sel b.block_children with
        | [] -> [ b ]
        | _ ->
            changed := true;
            (* children after the last selected become its children;
               children before the first selected stay with the parent *)
            let prefix, after =
              let rec split acc = function
                | c :: tl when not (is_sel c) -> split (c :: acc) tl
                | rest -> List.rev acc, rest
              in
              split [] b.block_children
            in
            let selected, suffix =
              let rec take acc = function
                | c :: tl when is_sel c -> take (c :: acc) tl
                | rest -> List.rev acc, rest
              in
              take [] after
            in
            let parent_children = if logical then prefix @ suffix else prefix in
            let selected =
              match logical, List.rev selected, suffix with
              | false, last :: rprev, _ :: _ ->
                  let last =
                    { last with
                      block_children = last.block_children @ suffix }
                  in
                  List.rev (last :: rprev)
              | _ -> selected
            in
            { b with block_children = parent_children } :: selected)
      blocks
  in
  match
    map_list_where
      (fun b -> List.exists is_sel b.block_children)
      lift blocks
  with
  | Some blocks' when !changed ->
      Some blocks'
  | _ -> None

let outdent_blocks ~logical (page : page) (uuids : string list) : page option =
  Option.map (fun blocks -> {page with page_blocks = blocks})
    (outdent_in_blocks ~logical page.page_blocks uuids)

let selected_blocks uuids =
  let ids = Hashtbl.create (List.length uuids) in
  List.iter (fun id -> Hashtbl.replace ids id ()) uuids;
  (fun b -> Option.exists (Hashtbl.mem ids) b.block_uuid), Hashtbl.length ids

let delete_selected_in_blocks blocks uuids =
  let selected, _ = selected_blocks uuids in
  map_list_where selected (List.filter (Fun.negate selected)) blocks

(* Project only a single contiguous run within its sibling list. The
   worker resolves cross-parent moves and noncontiguous selections. *)
let reorder_in_blocks blocks uuids position =
  let selected, count = selected_blocks uuids in
  let rec split predicate prefix = function
    | b :: tail when predicate b -> split predicate (b :: prefix) tail
    | rest -> prefix, rest in
  let reorder parent siblings =
    let prefix, from_first = split (Fun.negate selected) [] siblings in
    let reversed, suffix = split selected [] from_first in
    if List.length reversed <> count then siblings else
    let moving = List.rev reversed in
    let next = match position, prefix, suffix with
      | `Up, prev :: earlier, _ -> List.rev_append earlier (moving @ (prev :: suffix))
      | `Down, _, next :: later -> List.rev_append prefix (next :: moving @ later)
      | (`Before target | `After target), _, _ ->
          let before, rest = split (Fun.negate (block_has_uuid target)) []
              (List.rev_append prefix suffix) in
          (match position, rest with
           | `Before _, _ :: _ -> List.rev_append before (moving @ rest)
           | `After _, b :: tail -> List.rev_append (b :: before) (moving @ tail)
           | _ -> siblings)
      | _ -> siblings in
    if next == siblings || List.for_all2 (==) siblings next then siblings
    else renumber_siblings ?parent next
  in
  map_siblings_where selected reorder blocks

let move_selected_top_blocks (page : page) uuids up =
  match reorder_in_blocks page.page_blocks uuids (if up then `Up else `Down) with
  | None -> page
  | Some page_blocks -> {page with page_blocks}

(* Preserve record identity across refresh decodes: a re-fetched block
   that is structurally unchanged keeps its previous record (and
   unchanged descendants theirs), so keyed reconcile's `==` fast path
   and row_sig's ~equal see the same object — fresh records for
   untouched rows would otherwise republish every mounted row on each
   refresh. Children pair by uuid, not position, so splices still match
   correctly. *)
let rec merge_blocks (prev : block list) (next : block list) : block list =
  match prev, next with
  | [], _ -> next
  | _, [] -> []
  | _ ->
      let table = Hashtbl.create (List.length prev) in
      List.iter
        (fun (b : block) ->
          match b.block_uuid with
          | Some u -> Hashtbl.replace table u b
          | None -> ())
        prev;
      List.map
        (fun (b : block) ->
          match b.block_uuid with
          | Some u -> (
              match Hashtbl.find_opt table u with
              | Some old -> merge_block old b
              | None -> b)
          | None -> b)
        next

and merge_block (old : block) (b : block) : block =
  if old = b then old
  else if old.block_uuid <> b.block_uuid then b
  else
    { b with
      block_children = merge_blocks old.block_children b.block_children
    ; block_embed_children =
        merge_blocks old.block_embed_children b.block_embed_children
    }
