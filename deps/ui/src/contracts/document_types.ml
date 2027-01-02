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
  ; block_long_form : bool (* logseq.property/long-form? *)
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
  ; block_updated_at : float option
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
  ; pdf_fallback_in_split : bool
  ; pdf_identity : string (* last 15 chars of key — container id suffix *)
  ; pdf_filename : string
  ; pdf_url : string
  ; pdf_original_path : string
  }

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
  ; page_long_form : bool (* logseq.property/long-form? *)
  }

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
