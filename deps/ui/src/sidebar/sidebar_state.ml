(* Sidebar state — favorites, recents, sticky-nav prefs and right-sidebar
   items. Area signals live on the app scheduler (Signal.signal_owner (ms)); async
   loads publish via Runtime.signal_set so the DOM updates outside the LUI
   event loop.

   Cross-area contract:
   - dispatches `ls:open-dialog` CustomEvent {detail: {name: <string>}}
     for dialogs owned by other areas: "settings", "import",
     "export-graph", "login", "delete-page", "plugins".
   - dispatches `ls:open-cards` (no detail) for the flashcards modal —
     cljs `[:modal/show-cards]` is its own event, not a named dialog.
   - listens for `ls:open-right-sidebar` {detail: {uuid}} (sdk
     `open_in_right_sidebar`, cmdk shift+enter) and document shift+click
     on page references and page titles to add right-sidebar
     items.
   - refresh: subscribes to the "sync-db-changes" broadcast via
     Runtime.on_sync and re-fetches sidebar data + the current route. *)

open Promise_ext
let t = I18n.t

let default_navs = [ "flashcards"; "all-pages" ]

(* A rendered right-sidebar entry. kind maps to .item-type-<kind>. *)
type item =
  { key : string
  ; kind : string
  ; uuid : string option
  ; title : string
  ; icon : Node_icon.t option
  ; breadcrumb : string list
  ; breadcrumb_watch : Wire.t list * bool
  ; blocks : Model.block list
  ; linked_refs : Model.block list
  ; page_ref : string option
  ; page : Model.page option (* source page for page/contents items *)
  ; props_collapsed : bool (* cljs: collapsed? = (not (entity/class? page)) *)
  ; collapsed : bool (* cljs :ui/sidebar-collapsed-blocks — panel body *)
  }

(* A panel owns a projection, while UUIDs and DB ordering remain shared. *)
let item_scope (item : item) = "sidebar-" ^ item.key

type item_source =
  { repo : string
  ; blocks : Model.block list ref
  ; refresh : Ui_effect.request
  ; unregister : unit -> unit
  }

type favorite_drop =
  { drop_source : string
  ; drop_target : string
  ; drop_placement : Drag_drop.placement
  ; drop_at_end : bool
  }

type t =
  { favorites : Model.page list Signal.state
  ; home_page : Model.page option Signal.state
  ; favorite_drop : favorite_drop option Signal.state
  ; recents : Model.page list Signal.state
  ; nav_checked : string list Signal.state
  ; nav_tag_uuids : (string * string) list Signal.state
  ; items : item list Signal.state
  ; block_sources : (string, item_source) Hashtbl.t
  ; open_menu : string Signal.state
  ; groups_collapsed : string list Signal.state
  ; left_width : float Signal.state
  ; right_fraction : float Signal.state
  ; viewport_w : float Signal.state
  ; restored_repo : string option ref
  ; restoring : bool ref
  ; history_repo : string option ref
  ; history_state : (string * Wire.t) list option ref
  }

let st_ref : t option ref = ref None

let right_sidebar_storage_key repo = "ls-right-sidebar-state:" ^ repo

let saved_right_sidebar repo =
  match Ui_services.storage_get (right_sidebar_storage_key repo) with
  | None -> Wire.Nil
  | Some text ->
      (try Edn.parse text with Edn.Parse_error message ->
        Ui_services.log_error ("Invalid saved right sidebar", message);
        Wire.Nil)

let core_sidebar_kind = function
  | "page" | "block" | "block-ref" | "contents" | "search" -> true
  | _ -> false

let restorable_sidebar_item wire =
  match Wire.map_get_string wire "kind", Wire.map_get_string wire "key",
        Wire.map_get_string wire "title" with
  | Some kind, Some _, Some _ -> core_sidebar_kind kind
  | _ -> false

let saved_sidebar_items saved =
  match Wire.get saved "items" with
  | Some (Wire.Array items | Wire.List items) ->
      (* Overlay/sidebar entries owned by plugins are runtime surfaces, not
         restorable document chrome. Dropping them here prevents a crashed
         session's persisted snapshot from resurrecting an orphaned plugin
         surface before (or without) its plugin activation. *)
      List.filter restorable_sidebar_item items
  | _ -> []

let right_sidebar_snapshot ?(save_item_order = false) ~previous ~repo ~open_ (items : item list) =
  let serialize (item : item) = Wire.Map
    [ Wire.Keyword "key", Wire.String item.key
    ; Wire.Keyword "kind", Wire.String item.kind
    ; Wire.Keyword "title", Wire.String item.title
    ; Wire.Keyword "uuid", (match item.uuid with Some uuid -> Wire.String uuid | None -> Wire.Nil)
    ; Wire.Keyword "ref", (match item.page_ref with Some value -> Wire.String value | None -> Wire.Nil)
    ] in
  let saved = saved_sidebar_items previous in
  let items =
    if not save_item_order && Wire.map_get_string previous "repo" = Some repo
       && List.length saved = List.length items then
      List.map (fun entry ->
        if Wire.map_get_string entry "kind" <> Some "search" then entry
        else
          match List.find_opt (fun (item : item) ->
            item.kind = "search" && Some item.key = Wire.map_get_string entry "key") items with
          | Some item -> serialize item
          | None -> entry) saved
    else List.map serialize (List.filter (fun (item : item) -> core_sidebar_kind item.kind) items)
  in
  Wire.Map [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "open?", Wire.Bool open_
           ; Wire.Keyword "items", Wire.Array items ]

let history_snapshot st =
  let items = Runtime.signal_get st.items in
  [ "ui/sidebar-open?", Wire.Bool (Runtime.model ()).Model.right_sidebar_open
  ; "sidebar/blocks", Wire.Array (List.map (fun (item : item) -> Wire.Map
      [ Wire.kw "key", Wire.String item.key
      ; Wire.kw "kind", Wire.String item.kind
      ; Wire.kw "title", Wire.String (if item.uuid = None then item.title else "")
      ; Wire.kw "uuid", (match item.uuid with Some uuid -> Wire.Uuid uuid | None -> Wire.Nil)
      ; Wire.kw "ref", (match item.uuid, item.page_ref with
          | None, Some value -> Wire.String value | _ -> Wire.Nil)
      ]) items)
  ; "ui/sidebar-collapsed-blocks", Wire.Map (List.filter_map (fun (item : item) ->
      if item.collapsed then Some (Wire.String item.key, Wire.Bool true) else None) items)
  ]

let persist_right_sidebar ?save_item_order st =
  let repo = Runtime.repo () in
  if repo <> "" then begin
    let after = history_snapshot st in
    if !(st.history_repo) = Some repo && not !(st.restoring) then
      Option.iter (fun before -> Editor_actions.History_ui.record_sidebar ~before ~after)
        !(st.history_state);
    st.history_repo := Some repo;
    st.history_state := Some after
  end;
  if not !(st.restoring) && repo <> "" then begin
    let open_ = (Runtime.model ()).Model.right_sidebar_open in
    let previous = saved_right_sidebar repo in
    let saved = right_sidebar_snapshot ?save_item_order ~previous ~repo
        ~open_ (Runtime.signal_get st.items) in
    if saved <> previous then
      Ui_services.storage_set (right_sidebar_storage_key repo) (Edn.to_string saved)
  end

let retire_missing_sources st =
  let live = List.fold_left (fun scopes item ->
    Editor_state.String_set.add (item_scope item) scopes)
      Editor_state.String_set.empty (Runtime.signal_get st.items) in
  let editing = if Editor_state.ready () then Editor_state.editing () else None in
  let retired = Hashtbl.fold (fun scope source retired ->
    if Editor_state.String_set.mem scope live
       || (match editing with Some editing -> editing.Editor_state.scope = scope | None -> false)
    then retired else (scope, source) :: retired) st.block_sources [] in
  List.iter (fun (scope, source) ->
    source.unregister ();
    Hashtbl.remove st.block_sources scope;
    if Editor_state.ready () && Editor_state.selection_scope () = scope then
      Editor_actions.clear_selection
        ~scope:(match Runtime.route () with Model.Block_zoom uuid -> "zoom-" ^ uuid | _ -> "main") ()) retired

let bind_editor_sources st (ctx : Lui_ui.ui_context) =
  Editor_state.ensure ctx;
  let subscription = Signal.subscribe ~emit_initial:false (Editor_state.editing_target_sig ())
      (fun _ -> retire_missing_sources st) in
  Signal.on_dispose ctx.ui_scope (fun () -> Signal.dispose_subscription subscription)

let set_items ?save_item_order st items =
  let repo = Runtime.repo () in
  List.iter (fun item ->
    let scope = item_scope item in
    let existing = Hashtbl.find_opt st.block_sources scope in
    match existing with
    | Some source when source.repo = repo -> source.blocks := item.blocks
    | _ ->
        Option.iter (fun source -> source.unregister ()) existing;
        let blocks = ref item.blocks in
        let focused_root = match item.kind with
          | "block" | "block-ref" -> item.uuid
          | _ -> None in
        let refresh = Ui_effect.request () in
        let page_is_library = Option.exists (fun p -> p.Model.page_is_library) item.page in
        let publish_blocks next =
          let next =
            if page_is_library then Decode.pages_only next else next
          in
          ignore (Ui_effect.issue refresh);
          blocks := next;
          Signal.update st.items (List.map (fun (current : item) ->
            if current.key <> item.key then current
            else { current with blocks = next; page = Option.map
                     (fun page -> { page with Model.page_blocks = next }) current.page })) in
        let unregister = Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
          ?focused_root ~publish_blocks ~page_is_library ~sync_committed_titles:true
          (fun () -> if Runtime.repo () = repo then !blocks else []) in
        Hashtbl.replace st.block_sources scope {repo; blocks; refresh; unregister}) items;
  Runtime.signal_set st.items items;
  retire_missing_sources st;
  (* Keep a closing editor's source until the ordinary save/exit completes. *)
  (if Editor_state.ready () then
    match Editor_state.editing () with
    | Some editing when Hashtbl.mem st.block_sources editing.Editor_state.scope
        && not (List.exists (fun item -> item_scope item = editing.Editor_state.scope) items) ->
        Editor_actions.exit_edit ~select:false
    | _ -> ());
  persist_right_sidebar ?save_item_order st

(* the live model signal — stored at init so document-event handlers
   read current model state without a shadow ref of their own *)
let model_signal = Runtime.model_source

let model () =
  match !model_signal with
  | Some ms -> Signal.get ms
  | None -> Model.initial
let hook_installed = State_cell.Once.make ()
let loaded_repo : string option ref = ref None
let last_page_key : string option ref = ref None

(* ---------- dom event helpers (host ops via the Ui_services dom group) ---------- *)

let closest (target : Ui_services.el) sel = target.Ui_services.closest sel

let prevent_default (ev : Ui_services.ev) = ev.Ui_services.prevent_default ()

(* open state for the left-sidebar link-item menu: (page ref, is-recent,
   anchor cx, anchor top, anchor bottom). open_menu carries "lp-<ref>"
   while this holds the rest of the menu context *)
let lp_ctx : (string * bool * float * float * float) option ref =
  ref None

(* cljs popup-show!: pointer-opened dropdowns re-anchor to the event
   target element's rect — (center-x, top, bottom); falls back to a 1px
   point at the pointer when no element resolves *)
let anchor_of_raw_target (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some tgt ->
      let x, y, w, h = tgt.Ui_services.rect () in
      if x = 0. && y = 0. && w = 0. && h = 0. then
        (* hosts without element geometry anchor at the pointer *)
        (ev.x, ev.y, ev.y)
      else (x +. (w /. 2.), y, y +. h)
  | None -> (ev.x, ev.y, ev.y)

(* a popover's trigger sits inside the layer's owned set, so pressing
   it while the popover is open never produces an outside-dismiss —
   the press itself must close the menu (click-once open, click-again
   close) *)
let toggle_menu st name =
  Runtime.signal_set st.open_menu
    (if Runtime.signal_get st.open_menu = name then "" else name)

let open_lp_menu st ~target ~recent ~ax ~atop ~abot =
  lp_ctx := Some (target, recent, ax, atop, abot);
  Runtime.signal_set st.open_menu ("lp-" ^ target)

let click_target sel (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some tgt -> tgt.Ui_services.closest sel
  | None -> None

let detail_string name (ev : Ui_services.ev) = ev.Ui_services.detail name

(* ---------- docked-split geometry ----------
   Keep the reference units: left pixels, right viewport ratio. Only
   the right split boundary converts its ratio to a divider-free fraction. *)

let class_add (el : Ui_services.el) c = el.Ui_services.add_class c
let class_rm (el : Ui_services.el) c = el.Ui_services.remove_class c

let clampf lo hi x = if x < lo then lo else if x > hi then hi else x

let left_width_min = 240
let left_width_max = 460
let left_width_default = 246.
let left_width_key = "ls-left-sidebar-width-px"
let right_fraction_min = 0.1
let right_fraction_max = 0.7
let right_fraction_default = 0.3
let right_width_default_max = 420.
let default_right_fraction viewport =
  if viewport <= 0. then right_fraction_default
  else Float.min right_fraction_default (right_width_default_max /. viewport)

let fraction_of_storage ~key ~default =
  match Ui_services.storage_get key with
  | Some s -> (
      let s = Ui_services.storage_unquote s |> String.trim in
      match Float.of_string_opt s with
      | Some f when f > 0. && f < 1. -> f
      | _ ->
          Toast.warning_when_ready (I18n.tf "settings.preference/invalid-ignored" [ key ]);
          default)
  | None -> default

let store_fraction key f =
  Ui_services.storage_set key (Printf.sprintf "%.4g" f)

let on_left_split_resize st v =
  let width = clampf (float left_width_min) (float left_width_max) v in
  Runtime.signal_set st.left_width width;
  Ui_services.storage_set left_width_key (Printf.sprintf "%.8g" width)

(* the right dock is the split's SECOND pane — its fraction is 1 - v *)
let on_right_split_resize st v =
  let viewport = Runtime.signal_get st.viewport_w in
  let minimum = Float.max right_fraction_min (320. /. viewport) in
  let f = clampf minimum right_fraction_max
    (1. -. v) in
  Runtime.signal_set st.right_fraction f;
  store_fraction "ls-right-sidebar-width" f

(* below 640px the left pane leaves grid flow (position:fixed overlay),
   so the docked split fraction must collapse or the empty track would
   still hold space *)
let left_docked (open_ : bool) (vw : float) = open_ && vw >= 640.

(* Visual cap used when both docks compete for space. The stored preferences
   remain independent; this only describes the width currently allocated to
   the right dock. *)
let effective_right_fraction ~left_open ~left_width ~viewport fraction =
  let left = if left_docked left_open viewport then left_width else 0. in
  Float.min fraction
    (Float.max 0. ((viewport -. left -. 180.) /. viewport))

let left_inner_width width viewport =
  max 0 (int_of_float (Float.round (if viewport<640. then viewport*.0.74 else width))-1)

(* ---------- edge-swipe + small-viewport behavior (cljs
   left_sidebar.cljs) ----------
   touchstart/move/end on #left-sidebar: a rightward drag from the
   collapsed rail opens the sidebar, a leftward drag while open closes
   it. While |dx| > 20px the layout carries .is-touching and
   .left-sidebar-inner follows the finger via translate3d; the
   shade-mask opacity tracks the drag ratio. Below 640px taps on
   navigation targets inside the sidebar also close it. *)

(* cljs util/sm-breakpoint? — viewport width < 640 *)
let sm_breakpoint () = Ui_services.dom_viewport_width () < 640.

let touch_before : (float * float) option ref = ref None
let touch_dx = ref 0.
let touch_pending = ref false

let touch_coord (ev : Ui_services.ev) i =
  List.nth_opt ev.Ui_services.touches i

let left_touch_x ev i =
  match touch_coord ev i with Some (x, _) -> Some x | None -> None

let left_touch_y ev i =
  match touch_coord ev i with Some (_, y) -> Some y | None -> None

let set_el_style (el : Ui_services.el) name v = el.Ui_services.set_style name v

let apply_touch_drag sb dx =
  let open_ = (model ()).Model.left_sidebar_open in
  (match Ui_services.dom_query "#left-sidebar .left-sidebar-inner" with
   | Some inner ->
       let w = inner.Ui_services.offset_width () in
       let tx =
         if dx > 0. then
           (* opening drag: reveal from -100% toward 0 *)
           let clamped = if dx > w then w else dx in
           Printf.sprintf "translate3d(calc(%.0fpx - 100%%), 0, 0)"
             clamped
         else
           (* closing drag: shift left in px (cljs magnifies the ratio
              to -% — px keeps the finger-tracking feel without the
              off-screen jump) *)
           Printf.sprintf "translate3d(%.0fpx, 0, 0)" dx
       in
       set_el_style inner "transform" tx;
       (match Ui_services.dom_query "#left-sidebar > .shade-mask" with
        | Some mask ->
            let ratio =
              if dx > 0. then clampf 0. 1. (dx /. w)
              else clampf 0. 1. (1. +. (dx /. w))
            in
            (* the mask only matters while open or while opening; when
               closed and not yet pending keep it transparent *)
            if open_ || dx > 0. then
              set_el_style mask "opacity"
                (Printf.sprintf "%.2f" ratio)
        | None -> ())
   | None -> ());
  if not !touch_pending then (
    touch_pending := true;
    class_add sb "is-touching")

let clear_touch_drag () =
  touch_before := None;
  touch_dx := 0.;
  touch_pending := false;
  (match Ui_services.dom_query "#left-sidebar" with
   | Some sb -> class_rm sb "is-touching"
   | None -> ());
  (match Ui_services.dom_query "#left-sidebar .left-sidebar-inner" with
   | Some inner -> set_el_style inner "transform" ""
   | None -> ());
  match Ui_services.dom_query "#left-sidebar > .shade-mask" with
  | Some mask -> set_el_style mask "opacity" ""
  | None -> ()

let on_doc_touchstart ev =
  match click_target "#left-sidebar" ev with
  | Some _ -> (
      match left_touch_x ev 0, left_touch_y ev 0 with
      | Some x, Some y -> touch_before := Some (x, y)
      | _ -> ())
  | None -> ()

let on_doc_touchmove ev =
  match !touch_before with
  | Some (bx, _by) -> (
      match left_touch_x ev 0 with
      | Some ax ->
          let dx = ax -. bx in
          touch_dx := dx;
          if Float.abs dx > 20. then
            (match Ui_services.dom_query "#left-sidebar" with
             | Some sb -> apply_touch_drag sb dx
             | None -> ())
      | None -> ())
  | None -> ()

let on_doc_touchend _ev =
  if !touch_pending then begin
    let open_ = (model ()).Model.left_sidebar_open in
    let dx = !touch_dx in
    (* cljs: >40px rightward opens the closed sidebar; >30px leftward
       closes the open one *)
    if (not open_ && dx > 40.) || (open_ && dx < -30.) then
      Runtime.send Action.Toggle_left_sidebar
  end;
  clear_touch_drag ()

(* ---------- storage ---------- *)

let nav_checked_of_storage () =
  match Ui_services.storage_get "ls-sidebar-navigations" with
  | Some s -> (
      try
        match Edn.parse s with
        | Wire.List xs | Wire.Array xs | Wire.Set xs ->
            List.filter_map Wire.as_keyword xs
        | _ -> default_navs
      with _ -> default_navs)
  | None -> default_navs

let persist_nav_checked xs =
  Ui_services.storage_set "ls-sidebar-navigations"
    (Edn.to_string (Wire.List (List.map (fun n -> Wire.Keyword n) xs)))

let rec take n xs =
  match n, xs with
  | 0, _ | _, [] -> []
  | n, x :: tl -> x :: take (n - 1) tl

let recent_ids_of_storage repo =
  match Ui_services.storage_get "recent-pages" with
  | Some s -> (
      try
        match Edn.parse s with
        | Wire.Map kvs -> (
            match
              List.find_map
                (fun (k, v) ->
                  match k with
                  | Wire.String r | Wire.Keyword r | Wire.Symbol r ->
                      if r = repo then Some v else None
                  | _ -> None)
                kvs
            with
            | Some v -> List.filter_map Wire.as_int (Wire.elems v)
            | None -> [])
        | _ -> []
      with _ -> [])
  | None -> []

let push_recent repo id =
  let previous = recent_ids_of_storage repo in
  if List.mem id previous then () else
  let ids = id :: take 14 previous in
  (* merge into the stored per-graph map — rewriting the whole value
     would drop every other repo's recents on each visit *)
  let kvs =
    match Ui_services.storage_get "recent-pages" with
    | Some s -> (
        try
          match Edn.parse s with
          | Wire.Map kvs ->
              List.filter
                (fun (k, _) ->
                  match k with
                  | Wire.String r | Wire.Keyword r | Wire.Symbol r ->
                      r <> repo
                  | _ -> true)
                kvs
          | _ -> []
        with _ -> [])
    | None -> []
  in
  Ui_services.storage_set "recent-pages"
    (Edn.to_string
       (Wire.Map
          ((Wire.String repo, Wire.Array (List.map (fun i -> Wire.Int i) ids))
           :: kvs)))

(* ---------- worker loaders ---------- *)

let pages_of_wire w =
  match w with
  | Wire.Array xs | Wire.List xs -> List.filter_map Decode.page_of_summary xs
  | _ -> []

let then_keep p k =
  ignore
    ((let* w = p in
     k w;
     Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ ->
            Ui_services.log_error "sidebar loader failed";
            Js.Promise.resolve ()))

(* loads race with writes (push_recent/set-page-favorite) and with each
   other via the sync-db-changes broadcast; a stale RPC resolving last would
   clobber fresher state, so only the latest issued load may apply *)
let favorites_gen = ref 0

let load_favorites repo st =
  incr favorites_gen;
  let gen = !favorites_gen in
  then_keep
    (Runtime.invoke1 "thread-api/get-favorite-pages" (Wire.String repo))
    (fun w ->
      if gen = !favorites_gen && Runtime.repo () = repo then
        Runtime.signal_set st.favorites (pages_of_wire w))

let recents_gen = ref 0

let load_recents repo st =
  incr recents_gen;
  let gen = !recents_gen in
  let ids =
    Wire.List (List.map (fun i -> Wire.Int i) (recent_ids_of_storage repo))
  in
  then_keep
    (Runtime.invoke2 "thread-api/get-recent-pages" (Wire.String repo) ids)
    (fun w ->
      if gen = !recents_gen && Runtime.repo () = repo then
        Runtime.signal_set st.recents (pages_of_wire w))

let configured_home (m : Model.t) =
  Option.bind (Wire.get m.graph_config "default-home") (fun home ->
    Option.bind (Wire.map_get_string home "page") (fun name ->
      if String.trim name = "" then None else Some name))

let home_route_active (m : Model.t) home =
  match m.route, m.route_page, home with
  | Model.Page _, Some current, Some home ->
      current.Model.page_uuid <> None && current.page_uuid = home.Model.page_uuid
  | _ -> false

let home_request = Ui_effect.request ()
let home_context = ref None

let load_home_page repo st =
  let name = configured_home (model ()) in
  home_context := Some (repo, name);
  let gen = Ui_effect.issue home_request in
  match name with
  | None -> Runtime.signal_set st.home_page None
  | Some name ->
      then_keep
        (Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo)
           (Wire.String name))
        (fun info ->
          if Ui_effect.is_current home_request gen && Runtime.repo () = repo then
            Runtime.signal_set st.home_page (Decode.page_of_summary info))

let nav_tag_uuids_req = Ui_effect.request ()

let load_nav_tag_uuids repo st =
  let gen = Ui_effect.issue nav_tag_uuids_req in
  Runtime.signal_set st.nav_tag_uuids [];
  let pull_cls cls =
    let* w =
      Runtime.invoke3 "thread-api/pull" (Wire.String repo)
        (Wire.String "[:block/uuid]")
        (Wire.Keyword cls)
    in
    Js.Promise.resolve (Wire.map_get_uuid w "block/uuid")
  in
  then_keep
    (Js.Promise.all2
       (pull_cls "logseq.class/Asset", pull_cls "logseq.class/Task"))
    (fun (asset, task) ->
      if Ui_effect.is_current nav_tag_uuids_req gen && Runtime.repo () = repo then
        Runtime.signal_set st.nav_tag_uuids
          (List.filter_map Fun.id
             [ Option.map (fun uuid -> ("assets", uuid)) asset
             ; Option.map (fun uuid -> ("tasks", uuid)) task ]))

(* ---------- navigation ---------- *)

(* Ref value for get-page-route-info / get-page-blocks-tree: a bare uuid
   or page-name string. The [:block/uuid u] lookup-ref ARRAY that
   Router.page_ref builds decodes to a Vector that the endpoints'
   Ldb.get_page does not match (returns nil) — TODO(shared): fix
   Router.page_ref / Ldb.get_page so #/page/<uuid> hash routes work. *)
let route_ref s =
  if Wire.is_uuid_string s then Wire.Uuid s else Wire.String s

let push_page_route target =
  let target =
    if Wire.is_uuid_string target then target
    else Ui_services.uri_encode_component target
  in
  Runtime.mark_nav ();
  Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ target));
  Ui_services.dom_dispatch "ls:navigate"

(* cljs db-based-open-block-ref!: a page-ref to a Pdf-annotation opens
   the PDF viewer at that highlight instead of zooming the annotation
   block page. *)
let try_open_pdf_annotation target : bool Js.Promise.t =
  if not (Wire.is_uuid_string target) then Js.Promise.resolve false
  else
    let* w =
      Runtime.invoke3 "thread-api/pull" (Wire.String (Runtime.repo ()))
        (Wire.String
           "[:block/uuid :db/id :logseq.property/ls-type \
             :logseq.property.pdf/hl-value :logseq.property.pdf/hl-page \
             :logseq.property.pdf/hl-type :logseq.property.pdf/hl-image \
             {:logseq.property/asset [:db/id]} \
             {:block/tags [:db/ident]}]")
        (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid target ])
    in
    let b = Decode.block_of_wire w in
    let is_annot =
      b.Model.block_ls_type = Some "annotation"
      || List.mem "logseq.class/Pdf-annotation" b.block_tag_idents
    in
    if
      is_annot && b.block_asset_ref <> None && b.block_hl <> None
    then (
      Pdf_assets.open_block_ref b;
      Js.Promise.resolve true)
    else Js.Promise.resolve false

(* cljs redirect-to-page!: route-info first — hidden and
   private-built-in pages warn instead of navigating, and alias pages
   redirect to their source page *)
let navigate_to_page ?open_known target =
  let go ?info target =
    match open_known with
    | Some open_page -> open_page target info
    | None -> push_page_route target in
  ignore
    ((let* opened = match open_known with
      | Some _ -> Js.Promise.resolve false
      | None -> try_open_pdf_annotation target in
      if opened then Js.Promise.resolve ()
      else
        let* info =
          Runtime.invoke2 "thread-api/get-page-route-info"
            (Wire.String (Runtime.repo ())) (route_ref target)
        in
        let flag k =
          Option.value
            (Option.bind (Wire.get info k) Wire.as_bool)
            ~default:false
        in
        let blocked =
          (* cljs gates this on (not config/dev?) — our bundle is
             the dev build — and exempts the Recycle page *)
          (not (Ui_services.env_dev_build ()))
          && Wire.map_get_string info "block/title" <> Some "Recycle"
          && ((flag "hidden?" && not (flag "property?"))
              || (flag "built-in?" && flag "private-built-in?"))
        in
        if blocked then Toast.warning (I18n.t "nav/cannot-go-to-internal-page")
        else
          (match Wire.map_get_uuid info "alias-source-uuid" with
           | Some src -> go src
           | None -> go ~info target);
        Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ ->
            (* cljs treats a nil route-info as navigable *)
            go target;
            Js.Promise.resolve ()))

(* sidebar items only need decoded + tag-resolved blocks — ~plain skips
   the collapse/embed shaping that would touch editor state. Library
   remains a view projection though: it never renders ordinary blocks. *)
let fetch_blocks (p : Model.page) =
  let* blocks = Outliner_ops.fetch_page_blocks ~plain:true (Runtime.repo ()) p in
  let blocks =
    if p.Model.page_is_library then Decode.pages_only blocks else blocks
  in
  Js.Promise.resolve
    { p with
      Model.page_blocks = Model.merge_blocks p.Model.page_blocks blocks
    }
let open_dialog name = Ui_services.dom_open_dialog name

let open_cards () =
  if Model.flashcards_enabled (Runtime.model ()) then
    Ui_services.dom_dispatch "ls:open-cards"

let toggle_cards () = Ui_services.dom_dispatch "ls:toggle-cards"

let ensure_right_open () =
  if not (model ()).Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar

(* ---------- right-sidebar items ---------- *)

let item_of_page (p : Model.page) =
  { key = "page-" ^ Option.value p.Model.page_uuid ~default:p.page_title
  ; kind = "page"
  ; uuid = p.Model.page_uuid
  ; title = p.Model.page_title
  ; icon = p.Model.page_icon
  ; breadcrumb = []; breadcrumb_watch = ([], false)
  ; blocks = p.Model.page_blocks
  ; linked_refs = p.Model.page_linked_refs
  ; page = Some p
  ; props_collapsed = not p.Model.page_is_tag
  ; collapsed = false
  ; page_ref =
      Some
        (match p.Model.page_title with
         | "" -> (
             match p.Model.page_uuid with
             | Some u -> u
             | None -> "")
         | t -> t)
  }

let page_item_of_ref repo (target : string) : item option Js.Promise.t =
  let* info =
    Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String repo)
      (Wire.page_ref target)
  in
  match Decode.page_of_summary info with
  | None -> Js.Promise.resolve None
  | Some p ->
      let* p' = fetch_blocks p in
      let* refs = Router.fetch_refs_blocks p' in
      Js.Promise.resolve
        (Some
           (item_of_page
              { p' with
                Model.page_linked_refs = refs }))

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

let block_of_pair pair =
  match Wire.block_of_pair pair with Some b -> b | None -> Wire.Nil

let breadcrumb_titles resource =
  match Wire.get resource "ancestors" with
  | Some ancestors -> Title_refs.breadcrumb_titles ~refs:(Wire.get resource "ref-titles") ancestors
  | None -> failwith "Missing breadcrumb ancestors"

let block_item_of_uuid repo uuid : item option Js.Promise.t =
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
  match Wire.elems w with
  | [ pair ] -> (
      match block_of_pair pair with
      | Wire.Map _ as blk ->
          let b =
            (* the pair's flat `children` carry the full maps;
               splice them into block/children before decoding *)
            match Decode.nest_get_blocks pair with
            | Some w -> Decode.block_of_wire w
            | None -> Decode.block_of_wire blk
          in
          let key = Wire.Array [Wire.kw "block-breadcrumb"; Wire.Uuid uuid; Wire.Int 8] in
          let* snapshot = Runtime.invoke2 "thread-api/get-render-snapshots" (Wire.String repo)
              (Wire.Map [Wire.kw "blocks", Wire.Array []; Wire.kw "children", Wire.Array [];
                         Wire.kw "resources", Wire.Array [key]]) in
          Outliner_ops.check_loader_result snapshot;
          let crumbs = match Views_db.snapshot_value snapshot key with
            | Some resource -> breadcrumb_titles resource
            | None -> failwith "Missing block breadcrumb" in
          Js.Promise.resolve
            (Some
               { key = "block-" ^ uuid
               ; kind = "block"
               ; uuid = Some uuid
               ; title = b.Model.block_title
               ; icon = None
               ; breadcrumb = crumbs
               ; breadcrumb_watch = Views_wire.snapshot_slot_watch snapshot key
               ; blocks = [ b ]
               ; linked_refs = []
               ; page = None
               ; props_collapsed = true
               ; collapsed = false
               ; page_ref = List.nth_opt crumbs 0
               })
      | _ -> Js.Promise.resolve None)
  | _ -> Js.Promise.resolve None

(* cljs :contents item renders the built-in "Contents" page's own blocks
   (<build-sidebar-item> pulls the entity named "Contents"), and
   sidebar-action-block-lookup resolves :contents -> "Contents" so
   "Open as page" navigates to that page. *)
let contents_item repo : item option Js.Promise.t =
  let* v = page_item_of_ref repo "Contents" in
  match v with Some it ->
    Js.Promise.resolve
      (Some { it with key = "contents"; kind = "contents" })
| None -> Js.Promise.resolve None

let static_item key kind title =
  Some
    { key
    ; kind
    ; uuid = None
    ; title = t title
    ; icon = None
    ; breadcrumb = []; breadcrumb_watch = ([], false)
    ; blocks = []
    ; linked_refs = []
    ; page = None
    ; props_collapsed = true
    ; collapsed = false
    ; page_ref = None
    }

let has_item st key =
  List.exists (fun (i : item) -> i.key = key) (Runtime.signal_get st.items)


(* tiling migration (ADR 2026-12-05): legacy sidebar entries map onto
   layout payloads; strip panes replace the item list as the dock content *)
let layout_payload_of_item (item : item) =
  match item.kind with
  | "page" | "contents" -> (
      match item.uuid with
      | Some u -> Some (Layout_model.Page u)
      | None -> (
          match item.page_ref with
          | Some r -> Some (Layout_model.Page r)
          | None ->
              if item.kind = "contents" then Some Layout_model.Contents
              else None))
  | "block" | "block-ref" -> (
      match item.uuid with
      | Some u -> Some (Layout_model.Block u)
      | None -> None)
  | "contents-root" -> Some Layout_model.Contents
  | "help" -> Some Layout_model.Help
  | "search" -> Some (Layout_model.Search item.title)
  | _ -> Some (Layout_model.Sidebar_item item.key)

(* pane_items depends on this module, so the seeding entry is a hook it
   installs at init time instead of a direct call *)
let strip_pane_seeder : (int -> repo:string -> item -> unit) ref =
  ref (fun _ ~repo:_ _ -> ())

let open_in_layout_strip (item : item) =
  match !Layout_state.st_ref, layout_payload_of_item item with
  | Some lst, Some p ->
      Layout_state.open_in_strip lst p;
      (match List.find_opt
               (fun (l : Layout_model.leaf) -> l.Layout_model.payload = p)
               (Runtime.signal_get lst.Layout_state.layout).Layout_model.strip with
       | Some leaf ->
           !strip_pane_seeder leaf.Layout_model.leaf_id ~repo:(Runtime.repo ()) item
       | None -> ());
      true
  | _ -> false

let push_item st it =
  (* passthrough kinds (shortcut-settings, rtc, …) keep their entry in the
     legacy item list as the content store AND open a strip pane keyed to
     it; natively-mapped payloads (page/block/contents/help/search) live
     only in the layout strip *)
  let passthrough =
    match layout_payload_of_item it with
    | Some (Layout_model.Sidebar_item _) -> true
    | _ -> false
  in
  if (not passthrough) && open_in_layout_strip it then ()
  else begin
  (match passthrough, layout_payload_of_item it, !Layout_state.st_ref with
   | true, Some p, Some lst -> Layout_state.open_in_strip lst p
   | _ -> ());
  let items = Runtime.signal_get st.items in
  match List.find_opt (fun (current : item) -> current.key = it.key) items with
  | Some current ->
      set_items st
        ({ current with collapsed = false } ::
         List.filter (fun (other : item) -> other.key <> it.key) items)
  | None -> begin
    (* a sidebar block is its container's root — cljs mounts it with
       set-collapsed-block! false so its children show regardless of the
       db collapsed datom. Once per mount: refresh_items re-adds via
       signal_set and must not undo a user's collapse in this pane *)
    (match it.kind, it.uuid with
     | "block", Some u ->
         Editor_state.expand_root ~scope:(item_scope it) u
     | _ -> ());
    (* cljs sidebar-add-block! conses the entry — newest pane is on
       TOP of the sidebar item list, not appended at the bottom *)
    set_items st (it :: items)
  end
  end

(* cljs sidebar-add-block! :search — a cmdk-block pane pinned to the
   right sidebar, one per query *)
let add_search_item st q =
  let items = Runtime.signal_get st.items in
  let matches, others =
    List.partition (fun (item : item) -> item.kind = "search" && item.title = q) items
  in
  ensure_right_open ();
  match matches with
  | item :: _ ->
      set_items ~save_item_order:true st ({ item with collapsed = false } :: others)
  | [] ->
      push_item st
        { key = "search-" ^ Ui_services.env_random_uuid ()
        ; kind = "search"
        ; uuid = None
        ; title = q
        ; icon = Some (Node_icon.tabler ~color:"gray" "search")
        ; breadcrumb = []; breadcrumb_watch = ([], false)
        ; blocks = []
        ; linked_refs = []
        ; page = None
        ; props_collapsed = true
        ; collapsed = false
        ; page_ref = None
        }

let update_search_query st key query =
  let items = Runtime.signal_get st.items in
  let updated = List.map (fun (item : item) ->
    if item.key = key && item.kind = "search" then { item with title = query }
    else item) items in
  if updated <> items then set_items st updated

let remove_item st key =
  let rest =
    List.filter (fun (i : item) -> i.key <> key)
      (Runtime.signal_get st.items)
  in
  set_items st rest;
  (* cljs: once the last item is closed the right dock closes itself —
     same rule clear_items applies *)
  if rest = [] && (model ()).Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar

let toggle_props st key =
  set_items st
    (List.map
       (fun (i : item) ->
         if i.key = key then { i with props_collapsed = not i.props_collapsed }
         else i)
       (Runtime.signal_get st.items))

let move_item st key destination =
  let items = Runtime.signal_get st.items in
  match List.find_opt (fun (it : item) -> it.key = key) items with
  | None -> ()
  | Some item ->
      let rest = List.filter (fun (it : item) -> it.key <> key) items in
      let destination = max 0 (min (List.length rest) destination) in
      let rec insert index = function
        | items when index = 0 -> item :: items
        | [] -> [ item ]
        | first :: tail -> first :: insert (index - 1) tail
      in
      set_items ~save_item_order:true st (insert destination rest)

let toggle_collapsed st key =
  set_items st
    (List.map
       (fun (i : item) ->
         if i.key = key then { i with collapsed = not i.collapsed }
         else i)
       (Runtime.signal_get st.items))

let set_collapsed st key v =
  set_items st
    (List.map
       (fun (i : item) ->
         if i.key = key then { i with collapsed = v } else i)
       (Runtime.signal_get st.items))

let collapse_others st key v =
  set_items st
    (List.map
       (fun (i : item) ->
         if i.key = key then i else { i with collapsed = v })
       (Runtime.signal_get st.items))

let collapse_all st v =
  set_items st
    (List.map
       (fun (i : item) -> { i with collapsed = v })
       (Runtime.signal_get st.items))

let remove_rest st key =
  set_items st
    (List.filter (fun (i : item) -> i.key = key)
       (Runtime.signal_get st.items))

let clear_items st =
  set_items st [];
  if (model ()).Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar
;;

let add_promise st p =
  ignore
    (let* v = p in
    match v with Some it ->
      push_item st it;
      Js.Promise.resolve ()
  | None -> Js.Promise.resolve ())

let open_ref st target =
  let repo = Runtime.repo () in
  if repo = "" then ()
  else
    let p =
      (let* v = page_item_of_ref repo target in
      match v with Some it -> Js.Promise.resolve (Some it)
    | None ->
        if Wire.is_uuid_string target then
          block_item_of_uuid repo target
        else Js.Promise.resolve None)
    in
    ensure_right_open ();
    add_promise st p

let open_uuid ?(edit = false) st uuid =
  let context = Runtime.repo (), Runtime.route () in
  let repo = Runtime.repo () in
  if repo = "" then ()
  else
    let p =
      (let* ent = pull_entity repo uuid in
      match ent with
      | Wire.Map _ ->
          if is_page_entity ent then
            page_item_of_ref repo uuid
          else block_item_of_uuid repo uuid
      | _ ->
          if Wire.is_uuid_string uuid then
            block_item_of_uuid repo uuid
          else Js.Promise.resolve None)
    in
    ensure_right_open ();
    ignore (let* item = p in
      (match item with
       | Some item ->
           push_item st item;
           if edit && context = (Runtime.repo (), Runtime.route ()) then begin
             (* a natively-mapped payload lives only in the layout strip —
                editing must target the pane's rekeyed scope or the enter
                lands in a source-less legacy scope and never opens *)
             let strip_scope =
               match layout_payload_of_item item, !Layout_state.st_ref with
               | Some p, Some lst when (match p with Layout_model.Sidebar_item _ -> false | _ -> true) -> (
                   let layout = Runtime.signal_get lst.Layout_state.layout in
                   match List.find_opt (fun (l : Layout_model.leaf) -> l.Layout_model.payload = p) layout.Layout_model.strip with
                   | Some leaf -> Some (Printf.sprintf "sidebar-pane-%d" leaf.Layout_model.leaf_id)
                   | None -> None)
               | _ -> None
             in
             let scope = match strip_scope with Some s -> s | None -> item_scope item in
             Editor_actions.enter_edit ~scope uuid 0
           end
       | None -> ());
      Js.Promise.resolve ())

let open_block_references st uuid =
  let repo = Runtime.repo () in
  ignore ((let* item = block_item_of_uuid repo uuid in
    (match item with
     | Some item when Runtime.repo () = repo ->
         ensure_right_open ();
         push_item st {item with key = "block-ref-" ^ uuid; kind = "block-ref"}
     | _ -> ());
    Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("Opening block references failed",error);
      Js.Promise.resolve ()))

let open_today_journal st =
  let repo = Runtime.repo () in
  if repo <> "" then
    then_keep
      (Runtime.invoke2 "thread-api/get-journal-page-by-day" (Wire.String repo)
         (Wire.Int (Dates.today_journal_day ())))
      (fun page ->
        if Runtime.repo () = repo then
          match Wire.map_get_uuid page "block/uuid" with
          | Some uuid -> open_uuid st uuid
          | None -> ())

let open_sticky_item st kind =
  let repo = Runtime.repo () in
  if repo = "" then ()
  else begin
    (match List.find_opt (fun (it : item) -> it.key=kind) (Runtime.signal_get st.items) with
    | Some it -> push_item st it
    | None -> match kind with
    | "contents" ->
        add_promise st (contents_item repo)
    | "help" ->
        (match static_item "help" "help" (t "nav/help") with
         | Some it -> push_item st it
         | None -> ())
    | "shortcut-settings" ->
        (match
           static_item "shortcut-settings" "shortcut-settings"
             (t "help.shortcuts/label")
         with
         | Some it -> push_item st it
         | None -> ())
    | _ -> invalid_arg ("Unknown sidebar item: " ^ kind));
    ensure_right_open ()
  end

let open_shortcuts () =
  open_sticky_item (Option.get !st_ref) "shortcut-settings"

let ensure_contents st =
  let repo = Runtime.repo () in
  if repo <> "" && Runtime.signal_get st.items = [] then
    add_promise st (contents_item repo)

let refresh_item repo (it : item) : item Js.Promise.t =
  let fallback = Js.Promise.resolve it in
  match it.kind with
  | "contents" -> (let* v = contents_item repo in
                  match v with Some it' -> Js.Promise.resolve it'
                | None -> fallback)
  | "page" -> (
      match (match it.uuid with Some _ as uuid -> uuid | None -> it.page_ref) with
      | Some r ->
          (let* v = page_item_of_ref repo r in
          match v with Some it' -> Js.Promise.resolve it'
        | None -> fallback)
      | None -> fallback)
  | "block" | "block-ref" -> (
      match it.uuid with
      | Some u ->
          (let* v = block_item_of_uuid repo u in
          match v with Some it' -> Js.Promise.resolve
            { it' with key = it.key; kind = it.kind }
        | None -> fallback)
      | None -> fallback)
  | _ -> fallback

let refresh_items ?(matches = fun _ -> true) repo st =
  (* A delayed response can only replace the panel that requested it.
     Independent changes in two panels may finish in either order. *)
  let requests = Runtime.signal_get st.items |> List.filter_map (fun item ->
    match item.kind with
    | ("contents" | "page" | "block" | "block-ref") when matches item ->
        let scope = item_scope item in
        let source = Hashtbl.find st.block_sources scope in
        let token = Ui_effect.issue source.refresh in
        Some (let* fresh = refresh_item repo item in
          Js.Promise.resolve (scope, source, token, {fresh with key = item.key}))
    | _ -> None) in
  if requests <> [] then
    ignore
      ((let* arr = Js.Promise.all (Array.of_list requests) in
        let refreshed = Hashtbl.create (Array.length arr) in
        Array.iter (fun (scope, source, token, fresh) ->
          if Ui_effect.is_current source.refresh token &&
             Option.exists ((==) source) (Hashtbl.find_opt st.block_sources scope)
          then Hashtbl.replace refreshed fresh.key fresh) arr;
        if Runtime.repo () = repo && Hashtbl.length refreshed > 0 then
          set_items st (List.map (fun current ->
            match Hashtbl.find_opt refreshed current.key with
            | None -> current
            | Some fresh ->
                let blocks = Model.merge_blocks current.blocks fresh.blocks in
                { fresh with collapsed = current.collapsed; blocks
                ; page = Option.map (fun page ->
                    { page with Model.page_blocks = blocks }) fresh.page
                ; props_collapsed = current.props_collapsed })
            (Runtime.signal_get st.items));
        Js.Promise.resolve ())
       |> Js.Promise.catch (fun _ ->
              Ui_services.log_error "sidebar refresh failed";
              Js.Promise.resolve ()))

(* ---------- favorites ---------- *)

let favorite_order ~source ~target uuids =
  match Drag_drop.reorder ~key:Fun.id ~source ~target uuids with
  | Some (order, _) -> order
  | None -> uuids

let favorite_order_end ~source uuids =
  if List.mem source uuids then List.filter ((<>) source) uuids @ [ source ]
  else uuids

let favorite_pages_in_order pages uuids =
  let by_uuid = Hashtbl.create (List.length pages) in
  List.iter
    (fun (p : Model.page) ->
      match p.Model.page_uuid with
      | Some uuid -> Hashtbl.replace by_uuid uuid p
      | None -> ())
    pages;
  let ordered =
    List.filter_map (fun uuid -> Hashtbl.find_opt by_uuid uuid) uuids
  in
  if List.length ordered = List.length pages then ordered else pages

let favorite_uuids st =
  List.filter_map (fun (p : Model.page) -> p.Model.page_uuid)
    (Runtime.signal_get st.favorites)

let favorite_destination st ~source ~allow_end ~x ~y =
  let items = favorite_uuids st in
  let rows = Ui_services.dom_query_all "#left-sidebar .favorites .link-item[data-lp-ref]"
    |> List.filter_map (fun el ->
         Option.map (fun id -> el, id) (el.Ui_services.attr "data-lp-ref")) in
  match Drag_drop.hit_row ~x ~y rows with
  | Some target ->
      Option.map (fun (_, side) ->
        { drop_source = source; drop_target = target; drop_placement = side
        ; drop_at_end = false })
        (Drag_drop.reorder ~key:Fun.id ~source ~target items)
  | None when allow_end ->
      (match List.nth_opt (List.rev items) 0 with
       | Some target when target <> source && List.mem source items ->
           Some { drop_source = source; drop_target = target
                ; drop_placement = Drag_drop.After; drop_at_end = true }
       | _ -> None)
  | None -> None

let finish_favorite_drag st ~repo destination =
  if Runtime.repo () = repo then
    Option.iter (fun drop ->
      let uuids = favorite_uuids st in
      let reordered =
        if drop.drop_at_end then favorite_order_end ~source:drop.drop_source uuids
        else favorite_order ~source:drop.drop_source ~target:drop.drop_target uuids in
      if reordered <> uuids then begin
        incr favorites_gen;
        let pages = Runtime.signal_get st.favorites in
        Runtime.signal_set st.favorites (favorite_pages_in_order pages reordered);
        let refresh () =
          if Runtime.repo () = repo then load_favorites repo st;
          Js.Promise.resolve () in
        ignore ((let* _ =
          Runtime.invoke2 "thread-api/reorder-favorites" (Wire.String repo)
            (Wire.Array (List.map (fun uuid -> Wire.Uuid uuid) reordered)) in
          refresh ()) |> Js.Promise.catch (fun _ ->
            Ui_services.log_error "favorite reorder failed";
            refresh ()))
      end) destination

let toggle_favorite_uuid st u =
  match (model ()).Model.repo with
  | Some repo ->
      (* Read the target's current persisted state before toggling; a
         menu can remain open while another view changes its favorite. *)
      then_keep
        (Runtime.invoke2 "thread-api/favorited-page?" (Wire.String repo)
           (Wire.Uuid u))
        (fun w ->
          let fav = Wire.as_bool w = Some true in
          then_keep
            (Runtime.invoke3 "thread-api/set-page-favorite" (Wire.String repo)
               (Wire.Uuid u) (Wire.Bool (not fav)))
            (fun _ -> load_favorites repo st))
  | None -> ()

let toggle_favorite st =
  let model = Runtime.model () in
  match model.Model.route, model.Model.route_page with
  | Model.Page _, Some p -> (
      match p.Model.page_uuid with
      | Some u -> toggle_favorite_uuid st u
      | None -> ())
  | _ -> ()

let unfavorite st uuid =
  match (model ()).Model.repo with
  | Some repo ->
      then_keep
        (Runtime.invoke3 "thread-api/set-page-favorite" (Wire.String repo)
           (Wire.Uuid uuid) (Wire.Bool false))
        (fun _ -> load_favorites repo st)
  | None -> ()

(* ---------- model / worker wiring ---------- *)

(* affected-keys gating: page-set tags (membership/lookup/rename/
   journal/recycle/class changes) refresh the lists; a right-sidebar
   item refreshes when its root or an outliner descendant changes. *)
let page_set_tags =
  [ "page-membership"; "page-lookup"; "route-page"; "journals"
  ; "recycle-roots"; "class-tree" ]

let item_hits affected =
  let changed = Hashtbl.create (List.length affected) in
  List.iter (function
      | Wire.Array [ Wire.Keyword ("entity" | "children"); Wire.Uuid uuid ] ->
          Hashtbl.replace changed uuid ()
      | _ -> ())
    affected;
  let hit uuid = Hashtbl.mem changed uuid in
  let rec block_hits (b : Model.block) =
    Option.exists hit b.block_uuid || List.exists block_hits b.block_children
  in
  fun (item : item) ->
    let keys, all = item.breadcrumb_watch in
    all || List.exists (fun key -> List.mem key affected) keys ||
    (Hashtbl.length changed > 0 &&
     (Option.exists hit item.uuid || List.exists block_hits item.blocks))

let navigation_hits affected pages =
  let hit uuid = List.mem (Subs_state.watch_key_uuid "entity" uuid) affected in
  List.exists (fun (page : Model.page) ->
    Option.fold ~none:false ~some:hit page.page_uuid
    || List.exists hit page.page_tag_uuids) pages

let on_sync st affected =
  match (model ()).Model.repo with  | Some repo ->
      (* the route reload comes from Worker_events.dispatch's debounced
         Router.reload — refetching it here too doubled the work per
         broadcast *)
      let sets_hit =
        affected = []
        || List.exists
             (fun k ->
               match Subs_state.key_tag k with
               | Some t -> List.mem t page_set_tags
               | None -> false)
             affected
      in
      if sets_hit || navigation_hits affected (Runtime.signal_get st.favorites) then
        load_favorites repo st;
      if sets_hit || navigation_hits affected (Runtime.signal_get st.recents) then
        load_recents repo st;
      if sets_hit || navigation_hits affected
          (Option.to_list (Runtime.signal_get st.home_page)) then
        load_home_page repo st;
      if sets_hit then refresh_items repo st
      else refresh_items ~matches:(item_hits affected) repo st
  | None -> ()

let install_worker_hook st =
  State_cell.Once.run hook_installed (fun () ->
    ignore (Runtime.on_sync (on_sync st)))
let page_key (p : Model.page) =
  match p.Model.page_uuid with
  | Some u -> "u:" ^ u
  | None -> "d:" ^ string_of_int (Option.value p.Model.page_db_id ~default:0)


(* Own transactions do not receive a remote sync echo. Publish their
   current page metadata without retaining its outliner in navigation. *)
let publish_navigation_page st (page : Model.page) =
  let outdated (old : Model.page) =
    (match page.page_uuid, old.page_uuid with
     | Some a, Some b -> a=b
     | _ -> page.page_db_id<>None && page.page_db_id=old.page_db_id)
    && (old.page_title<>page.page_title || old.page_navigation_title<>page.page_navigation_title
        || old.page_icon<>page.page_icon
        || old.page_is_tag<>page.page_is_tag || old.page_is_property<>page.page_is_property
        || old.page_tags<>page.page_tags || old.page_tag_idents<>page.page_tag_idents
        || old.page_tag_uuids<>page.page_tag_uuids || old.page_tag_db_ids<>page.page_tag_db_ids
        || old.page_tag_icons<>page.page_tag_icons) in
  let publish state =
    let pages=Runtime.signal_get state in
    if List.exists outdated pages then
      Runtime.signal_set state (List.map (fun (old : Model.page) ->
        if not (outdated old) then old else
          {old with page_title=page.page_title;page_navigation_title=page.page_navigation_title;
            page_icon=page.page_icon;
            page_is_tag=page.page_is_tag;page_is_property=page.page_is_property;
            page_tags=page.page_tags;page_tag_idents=page.page_tag_idents;
            page_tag_uuids=page.page_tag_uuids;page_tag_db_ids=page.page_tag_db_ids;
            page_tag_icons=page.page_tag_icons}) pages) in
  publish st.favorites;
  publish st.recents

let history_request = Ui_effect.request ()

let restore_history_state st state =
  let repo = Runtime.repo () in
  let generation = Ui_effect.issue history_request in
  let before = history_snapshot st in
  let open_ = match Wire.get state "ui/sidebar-open?" with
    | Some (Wire.Bool value) -> value
    | _ -> invalid_arg "Sidebar history must contain its open state" in
  let collapsed = Option.get (Wire.get state "ui/sidebar-collapsed-blocks") in
  let originals = match Wire.get state "sidebar/blocks" with
    | Some (Wire.List items | Wire.Array items) -> List.map (fun wire ->
        let key = Option.get (Wire.map_get_string wire "key") in
        let kind = Option.get (Wire.map_get_string wire "kind") in
        let title = Option.get (Wire.map_get_string wire "title") in
        let item = Option.get (static_item key kind title) in
        { item with uuid = Wire.map_get_uuid wire "uuid";
                    page_ref = Wire.map_get_string wire "ref";
                    collapsed = Wire.map_get collapsed key = Some (Wire.Bool true) }) items
    | _ -> invalid_arg "Sidebar history must contain its items" in
  let originals = Array.of_list originals in
  let* items = Js.Promise.all (Array.map (refresh_item repo) originals) in
  if Runtime.repo () = repo && Ui_effect.is_current history_request generation
     && history_snapshot st = before then begin
    let restoring = !(st.restoring) in
    st.restoring := true;
    set_items st (Array.to_list (Array.mapi (fun index item ->
      let original = originals.(index) in
      { item with key = original.key; kind = original.kind; collapsed = original.collapsed }) items));
    if (Runtime.model ()).Model.right_sidebar_open <> open_ then
      Runtime.send Action.Toggle_right_sidebar;
    st.restoring := restoring;
    persist_right_sidebar ~save_item_order:true st
  end;
  Js.Promise.resolve ()

let bind_history st =
  Editor_actions.History_ui.sidebar_snapshot := (fun () -> history_snapshot st);
  Editor_actions.History_ui.restore_sidebar := restore_history_state st

let restore_right_sidebar st (m : Model.t) =
  match m.repo with
  | Some repo when m.phase = Model.Ready && !(st.restored_repo) <> Some repo ->
      let switching_graphs = Option.is_some !(st.restored_repo) in
      st.restored_repo := Some repo;
      st.restoring := true;
      let saved = saved_right_sidebar repo in
      let should_open = Wire.map_get_string saved "repo" = Some repo
                        && Wire.get saved "open?" = Some (Wire.Bool true) in
      if switching_graphs then set_items st [];
      if (should_open && not m.right_sidebar_open)
         || (switching_graphs && not should_open && m.right_sidebar_open) then
        Runtime.send Action.Toggle_right_sidebar;
      let originals =
        if not should_open then []
        else List.map (fun wire ->
          let key = Option.get (Wire.map_get_string wire "key")
          and kind = Option.get (Wire.map_get_string wire "kind")
          and title = Option.get (Wire.map_get_string wire "title") in
          let item = Option.get (static_item key kind title) in
          { item with uuid = Wire.map_get_uuid wire "uuid";
                      page_ref = Wire.map_get_string wire "ref" }) (saved_sidebar_items saved)
      in
      let hydrated = Js.Promise.all (Array.of_list (List.map (refresh_item repo) originals))
          |> Js.Promise.catch (fun _ ->
              Ui_services.log_error "Right sidebar restore failed";
              Js.Promise.resolve (Array.of_list originals)) in
      ignore (let* items = hydrated in
        if !(st.restored_repo) = Some repo && Runtime.repo () = repo then begin
          (* tiling migration (ADR 2026-12-05): legacy right-sidebar items
             become strip panes in the layout, once. The legacy list stays
             empty — the dock no longer renders it — and the legacy storage
             key is cleared so the migration never repeats. The dock open
             state carries over through right_sidebar_open above. *)
          (match !Layout_state.st_ref with
           | Some lst ->
               let payloads =
                 List.filter_map layout_payload_of_item (Array.to_list items)
               in
               (* strip is newest-first; iterate reversed so the visual
                  order matches the legacy top-to-bottom order *)
               List.iter
                 (fun p -> Layout_state.open_in_strip lst p)
                 (List.rev payloads);
               (* flush before dropping the legacy key: strip persistence
                  is debounced, and closing the app inside that window
                  would otherwise lose the migrated cards entirely *)
               Layout_state.flush_persist lst;
               Ui_services.storage_remove (right_sidebar_storage_key repo)
           | None ->
               (* no tiling layout mounted (native shell) — keep the
                  legacy restore path so saved panes are not dropped *)
               let current = Runtime.signal_get st.items in
               let restored = Array.to_list items |> List.filter (fun (item : item) ->
                 not (List.exists (fun (live : item) -> live.key = item.key) current)) in
               set_items st (current @ restored);
               persist_right_sidebar st);
          st.restoring := false
        end;
        Js.Promise.resolve ())
  | _ -> ()

let on_model st (m : Model.t) =
  if !(st.history_repo) <> m.repo then ignore (Ui_effect.issue history_request);
  restore_right_sidebar st m;
  persist_right_sidebar st;
  (match m.repo with
   | Some repo when !home_context <> Some (repo, configured_home m) ->
       Runtime.signal_set st.favorite_drop None;
       Runtime.signal_set st.home_page None;
       load_home_page repo st
   | None ->
       ignore (Ui_effect.issue home_request);
       home_context := None;
       Runtime.signal_set st.home_page None
   | _ -> ());
  (match m.Model.repo with
   | Some repo when !loaded_repo <> Some repo ->
       loaded_repo := Some repo;
       install_worker_hook st;
       load_favorites repo st;
       load_recents repo st;
       load_nav_tag_uuids repo st
   | _ -> ());
  (match m.Model.route_page with
   | Some p when m.Model.phase = Model.Ready ->
       publish_navigation_page st p;
       let key = page_key p in
       if !last_page_key <> Some key then (
         last_page_key := Some key;
         match m.Model.repo, p.Model.page_db_id with
         | Some repo, Some id ->
             (* recents only on explicit navigation (cljs
                redirect-to-page!), never boot/hashchange loads *)
             if Runtime.take_nav_mark () then (
               push_recent repo id;
               load_recents repo st)
         | _ -> ())
   | _ -> ());
  let menu = Runtime.signal_get st.open_menu in
  let owner_open =
    if String.starts_with ~prefix:"item-" menu then m.right_sidebar_open
    else m.left_sidebar_open in
  if menu <> "" && not owner_open then Runtime.signal_set st.open_menu ""

let close_menu st = Runtime.signal_set st.open_menu ""

(* anchor for the graphs-selector dropdown — the trigger row's
   bottom-left corner (cljs popup-show! align :start) *)
(* anchor for the right-sidebar item actions menu — (cx, top, bottom)
   of the event target, matching cljs popup-show! *)
type item_menu_anchor = Item_trigger | Item_rect of (float * float * float * float)
let im_anchor = ref Item_trigger

let open_item_menu st key ~ax ~atop ~abot =
  im_anchor := Item_rect (ax, atop, 0., abot -. atop);
  Runtime.signal_set st.open_menu ("item-" ^ key)

(* same toggle contract as toggle_menu, for the item-actions dots
   button; contextmenu callers keep open_item_menu since a right-click
   is a move/re-open gesture, not a toggle *)
let toggle_item_menu st key =
  im_anchor := Item_trigger;
  toggle_menu st ("item-" ^ key)

(* cljs left_sidebar.cljs x-menu-content: right-click or the dots
   button on a favorites/recent row opens the unfavorite/open-in-sidebar
   dropdown at the pointer; right-click on a right-sidebar item header
   opens its actions menu *)
let on_doc_contextmenu st ev =
  match click_target "#left-sidebar [data-lp-ref]" ev with
  | Some el -> (
      prevent_default ev;
      match el.Ui_services.attr "data-lp-ref" with
      | Some target ->
          let ax, atop, abot = anchor_of_raw_target ev in
          open_lp_menu st ~target
            ~recent:(el.Ui_services.attr "data-lp-recent" = Some "1")
            ~ax ~atop ~abot
      | None -> ())
  | None -> (
      match
        click_target "#right-sidebar .sidebar-item-header" ev
      with
      | Some hdr -> (
          (* sidebar items carry their key on accessibility_identifier
             (element id "sbi-<key>") since the component migration *)
          match closest hdr ".sidebar-item" with
          | Some it -> (
              prevent_default ev;
              match it.Ui_services.attr "id" with
              | Some id
                when String.length id > 4
                     && String.sub id 0 4 = "sbi-" ->
                  let ax, atop, abot = anchor_of_raw_target ev in
                  open_item_menu st
                    (String.sub id 4 (String.length id - 4))
                    ~ax ~atop ~abot
              | _ -> ())
          | None -> ())
      | None -> ())
;;

let page_ref_target ev = click_target "a.page-ref, a.tag" ev

let page_ref_destination el =
  (* UUID refs carry data-uuid since their resolved titles can change.
     Tag chips keep the UUID on the .block-tag wrapper. *)
  match el.Ui_services.attr "data-uuid" with
  | Some u when u <> "" -> Some u
  | _ ->
      match
        Option.bind (closest el ".block-tag[data-tag-uuid]")
          (fun chip -> chip.Ui_services.attr "data-tag-uuid")
      with
      | Some u when u <> "" -> Some u
      | _ -> el.Ui_services.attr "data-ref"

let open_ref_in_tab ref_ =
  Page_ops.cancel_title_navigation ();
  Option.iter (fun lst -> Layout_state.open_in_new_workspace lst (Layout_model.Page ref_))
    !Layout_state.st_ref

let on_doc_auxclick (ev : Ui_services.ev) =
  if ev.button = 1 && not ev.default_prevented && click_target "[data-cmdk-owner]" ev = None then
    let target =
      match page_ref_target ev with
      | Some el -> page_ref_destination el
      | None -> Option.bind (click_target "[data-lp-ref]" ev) (fun el -> el.Ui_services.attr "data-lp-ref")
    in
    Option.iter (fun ref_ -> prevent_default ev; open_ref_in_tab ref_) target

(* reference-click modifier vocabulary (Obsidian/browser-aligned):
   plain navigates the current pane in place, mod opens a workspace tab,
   mod+alt splits the main leaf, mod+alt+shift opens a floating pane, and
   shift opens the right strip. ctrl+click is macOS's right-click, so the
   platform picks the modifier key. *)
let activate_page_ref_gesture st ~ctrl ~shift ~meta ~alt ref_ =
  let mod_ = if Ui_services.env_is_mac () then meta else ctrl in
  let open_layout fn =
    match !Layout_state.st_ref with
    | Some lst ->
        let layout = Runtime.signal_get lst.Layout_state.layout in
        let mid = Layout_state.main_leaf_id layout in
        fn lst mid
    | None -> ()
  in
  if mod_ && alt && shift then begin
    Page_ops.cancel_title_navigation ();
    (match !Layout_state.st_ref with
     | Some lst ->
         Layout_state.open_floating lst (Layout_model.Page ref_)
           ~x:160. ~y:120. ~w:640. ~h:440.
     | None -> ())
  end
  else if mod_ && alt then begin
    Page_ops.cancel_title_navigation ();
    open_layout (fun lst mid -> Layout_state.open_split lst mid Layout_model.H (Layout_model.Page ref_))
  end
  else if mod_ then open_ref_in_tab ref_
  else if shift then begin
    Page_ops.cancel_title_navigation ();
    (match !Layout_state.st_ref with
     | Some lst -> Layout_state.open_in_strip lst (Layout_model.Page ref_)
     | None -> open_ref st ref_);
    ensure_right_open ()
  end else
    Page_ops.after_title_edit (fun () -> navigate_to_page ref_)

(* native element presses reach the dispatcher through the render_inline
   hook; the latest sidebar state is resolved at press time *)
let () =
  Render_inline.page_ref_gesture_press :=
    fun ~ctrl ~shift ~meta ~alt target ->
      (match !st_ref with
       | Some st -> activate_page_ref_gesture st ~ctrl ~shift ~meta ~alt target
       | None -> ())

let activate_page_ref st ev ref_ =
  activate_page_ref_gesture st ~ctrl:ev.Ui_services.ctrl
    ~shift:ev.Ui_services.shift ~meta:ev.Ui_services.meta
    ~alt:ev.Ui_services.alt ref_

let on_doc_click st ev =
  (* in-app anchors all render href="#" (page-ref, tag, link-item,
     timestamps) and navigate through their own handlers — without
     preventDefault the browser's "#" default stomps the programmatic
     hash and resolves a spurious Home/Journals load racing the real
     navigation *)
  (match click_target "a[href='#']" ev with
   | Some _ -> prevent_default ev
   | None -> ());
  (* Property chips own their gestures, including inside a page title. *)
  if click_target "[data-property-chip]" ev <> None then prevent_default ev
  else match page_ref_target ev with
  | Some el ->
      prevent_default ev;
      Option.iter (activate_page_ref st ev) (page_ref_destination el)
  | None ->
      (* cljs left_sidebar.cljs: below the sm breakpoint a tap on a
         navigation target inside the open sidebar closes it *)
      if sm_breakpoint () && (model ()).Model.left_sidebar_open
         && click_target
              "#left-sidebar .sidebar-navigations .item, \
               #left-sidebar .favorites .bd, \
               #left-sidebar .recent .bd, #left-sidebar .nav-header" ev <> None
      then Runtime.send Action.Toggle_left_sidebar
      else Option.iter (open_uuid st) (Block_selection.shift_page_title_uuid ev)

(* Keyboard activations registered by rows whose press logic is a
   view-local closure (nav items navigate through hash side effects
   rather than a page ref). The row carries data-kb-action="<key>" and
   the handler invokes the same closure its press would — one code
   path, no duplicated navigation logic. *)
let kb_actions : (string, bool -> unit) Hashtbl.t = Hashtbl.create 8

let register_kb_action key f = Hashtbl.replace kb_actions key f

(* Keyboard activation for sidebar rows. Real buttons/links activate
   themselves through the browser; the retained rows are plain divs, so
   Enter/Space on a focused row must run the same navigation as its press.
   Shift mirrors the click behavior: open in the right sidebar. *)
let sidebar_kb_target (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some el -> (
      (* A natively activatable focused element (the dots menu button)
         is the browser's job — activating the row here too would fire
         both actions. *)
      match el.Ui_services.closest "button, a[href], input, select, textarea" with
      | Some _ -> None
      | None -> (
          let from row =
            match row.Ui_services.attr "data-lp-ref" with
            | Some ref_ -> Some (`Page ref_)
            | None ->
                Option.bind (row.Ui_services.attr "data-kb-action")
                  (fun key -> Option.map (fun f -> `Action f)
                    (Hashtbl.find_opt kb_actions key))
          in
          match el.Ui_services.closest "#left-sidebar [data-lp-ref], #left-sidebar [data-kb-action]" with
          | Some row -> from row
          | None ->
              (* the focusable wrapper is the row's outer container, while
                 data-lp-ref rides the navigation target inside it *)
              match el.Ui_services.closest "#left-sidebar [tabindex]" with
              | Some wrap -> (
                  match wrap.Ui_services.query "[data-lp-ref], [data-kb-action]" with
                  | Some row -> from row
                  | None -> None)
              | None -> None))
  | None -> None

let on_doc_keydown st (ev : Ui_services.ev) =
  match ev.Ui_services.key with
  | Some k -> (
      match k with
      | "Enter"
        when Ui_services.env_native_block_controls ()
             && not (ev.composing || ev.default_prevented || ev.ctrl || ev.meta || ev.alt) ->
          (* The SDL host delivers keydown without the browser's anchor click. *)
          Option.iter (fun ref_ ->
            prevent_default ev;
            if not ev.repeat then activate_page_ref st ev ref_)
            (Option.bind (page_ref_target ev) page_ref_destination)
      | "Enter" | " "
        when not (ev.composing || ev.default_prevented || ev.repeat || ev.ctrl || ev.meta || ev.alt) -> (
          match sidebar_kb_target ev with
          | Some (`Page ref_) ->
              prevent_default ev;
              activate_page_ref st ev ref_;
              (* mirror the click path: below the sm breakpoint the open
                 sidebar is an overlay that must not cover the destination *)
              if sm_breakpoint () && (model ()).Model.left_sidebar_open then
                Runtime.send Action.Toggle_left_sidebar
          | Some (`Action f) ->
              prevent_default ev;
              f ev.Ui_services.shift;
              if sm_breakpoint () && (model ()).Model.left_sidebar_open then
                Runtime.send Action.Toggle_left_sidebar
          | None -> ())
      | _ -> ())
  | None -> ()

(* Measure before the delegated tooltip handlers read data-tooltip. A keyboard
   user focuses the row, while a pointer can land on the title itself. *)
let measure_title (title : Ui_services.el) =
  match title.attr "data-full-title" with
  | Some full when full <> "" ->
      let truncated = title.scroll_width () > title.offset_width () +. 1. in
      let current = title.attr "data-tooltip" in
      if truncated && current <> Some full then title.set_attr "data-tooltip" full
      else if not truncated && current <> None then title.rm_attr "data-tooltip"
  | _ -> ()

let on_measure_mousemove (ev : Ui_services.ev) =
  Option.bind ev.target (fun el -> el.closest "#left-sidebar .page-title")
  |> Option.iter measure_title

let on_measure_focus (ev : Ui_services.ev) =
  match ev.target with
  | Some el when el.closest "#left-sidebar :is(.favorite-item,.recent-item):focus-visible" <> None ->
      Option.iter measure_title (el.query ".page-title")
  | _ -> ()

let init (ms : Model.t Signal.signal) : t =
  match !st_ref with
  (* singleton in production, but its signals belong to the mounting
     app's scheduler — a second app in the same process (test harnesses
     boot several) must re-create it or reactives combining its signals
     with the new app's die inside their dynamic segments *)
  | Some st when (match !model_signal with Some prev -> prev == ms | None -> false) -> st
  | _ ->
      let owner = (Signal.signal_owner (ms)) in
      let st =
        { favorites = Signal.state owner []
        ; home_page = Signal.state owner None
        ; favorite_drop = Signal.state owner None
        ; recents = Signal.state owner []
        ; nav_checked = Signal.state owner (nav_checked_of_storage ())
        ; nav_tag_uuids = Signal.state owner []
        ; items = Signal.state owner []
        ; block_sources = Hashtbl.create 8
        ; open_menu = Signal.state owner ""
        ; groups_collapsed = Signal.state owner []
        ; left_width =
            Signal.state owner
              (match Ui_services.storage_get left_width_key with
               | None -> left_width_default
               | Some value -> (
                   match Float.of_string_opt (Ui_services.storage_unquote value) with
                   | Some width
                     when width >= float left_width_min
                          && width <= float left_width_max ->
                       width
                   | _ ->
                       Toast.warning_when_ready
                         (I18n.tf "settings.preference/invalid-ignored"
                            [ left_width_key ]);
                       left_width_default))
        ; right_fraction =
            Signal.state owner
              (fraction_of_storage ~key:"ls-right-sidebar-width"
                 ~default:
                   (default_right_fraction
                      (Ui_services.dom_viewport_width ())))
        ; viewport_w = Signal.state owner (Ui_services.dom_viewport_width ())
        ; restored_repo = ref None
        ; restoring = ref true
        ; history_repo = ref None
        ; history_state = ref None
        }
      in
      st_ref := Some st;
      model_signal := Some ms;
      bind_history st;
      ignore (Signal.subscribe ~emit_initial:false ms (on_model st));
      Ui_services.dom_on_document_event "ls:open-right-sidebar" (fun ev ->
          match detail_string "uuid" ev with
          | Some u -> open_uuid st u
          | None -> ());
      Ui_services.dom_on_document_event "click" (on_doc_click st);
      Ui_services.dom_on_document_event "auxclick" on_doc_auxclick;
      Ui_services.dom_on_document_event ~capture:true "contextmenu" (on_doc_contextmenu st);
      Ui_services.dom_on_document_event "keydown" (on_doc_keydown st);
      Ui_services.dom_on_document_event ~capture:true "mousemove" on_measure_mousemove;
      Ui_services.dom_on_document_event ~capture:true "focusin" on_measure_focus;
      Ui_services.dom_on_document_event "touchstart" on_doc_touchstart;
      Ui_services.dom_on_document_event "touchmove" on_doc_touchmove;
      Ui_services.dom_on_document_event "touchend" on_doc_touchend;
      Ui_services.dom_on_window_event "resize" (fun _ ->
          let w_new = Ui_services.dom_viewport_width () in
          Runtime.signal_set st.viewport_w w_new);
      st

let ensure ms = init ms

(* the singleton — set once init runs *)
let current () = !st_ref

(* cljs :ui/navigation-item-collapsed? — in-memory toggle keyed by the
   group's class ("favorites", "recent"); not persisted like cljs *)
let group_collapsed_sig st key =
  Signal.map (fun ks -> List.mem key ks) (Signal.value st.groups_collapsed)

let toggle_group_collapsed st key =
  let ks = Runtime.signal_get st.groups_collapsed in
  Runtime.signal_set st.groups_collapsed
    (if List.mem key ks then List.filter (fun k -> k <> key) ks else key :: ks)

let toggle_nav st nav checked =
  let cur = Runtime.signal_get st.nav_checked in
  let next =
    if checked then if List.mem nav cur then cur else cur @ [ nav ]
    else List.filter (fun n -> n <> nav) cur
  in
  Runtime.signal_set st.nav_checked next;
  persist_nav_checked next

let open_as_page st (it : item) =
  match it.page_ref with
  | Some r ->
      navigate_to_page r;
      close_menu st
  | None -> ()
