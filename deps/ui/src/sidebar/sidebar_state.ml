(* Sidebar state — favorites, recents, and sticky-nav prefs. Area signals live on the app scheduler (Signal.signal_owner (ms)); async
   loads publish via Runtime.signal_set so the DOM updates outside the LUI
   event loop.

   Cross-area contract:
   - dispatches `ls:open-dialog` CustomEvent {detail: {name: <string>}}
     for dialogs owned by other areas: "settings", "import",
     "export-graph", "login", "delete-page", "plugins".
   - dispatches `ls:open-cards` (no detail) for the flashcards modal —
     cljs `[:modal/show-cards]` is its own event, not a named dialog.
   - refresh: subscribes to the "sync-db-changes" broadcast via
     Runtime.on_sync and re-fetches sidebar data + the current route. *)

open Promise_ext
let t = I18n.t

let default_navs = [ "flashcards"; "all-pages" ]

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
  ; open_menu : string Signal.state
  ; groups_collapsed : string list Signal.state
  ; left_width : float Signal.state
  ; viewport_w : float Signal.state
  }

let st_ref : t option ref = ref None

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
let lp_ctx : (string * float * float * float) option ref =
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

let open_lp_menu st ~target ~ax ~atop ~abot =
  lp_ctx := Some (target, ax, atop, abot);
  Runtime.signal_set st.open_menu ("lp-" ^ target)

let click_target sel (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some tgt -> tgt.Ui_services.closest sel
  | None -> None

(* ---------- docked-split geometry ----------
   The width is stored in pixels. *)

let class_add (el : Ui_services.el) c = el.Ui_services.add_class c
let class_rm (el : Ui_services.el) c = el.Ui_services.remove_class c

let clampf lo hi x = if x < lo then lo else if x > hi then hi else x

let left_width_min = 240
let left_width_max = 460
let left_width_default = 246.
let left_width_key = "ls-left-sidebar-width-px"
let on_left_split_resize st v =
  let width = clampf (float left_width_min) (float left_width_max) v in
  Runtime.signal_set st.left_width width;
  Ui_services.storage_set left_width_key (Printf.sprintf "%.8g" width)

(* below 640px the left pane leaves grid flow (position:fixed overlay),
   so the docked split fraction must collapse or the empty track would
   still hold space *)
let left_docked (open_ : bool) (vw : float) = open_ && vw >= 640.

(* Small-viewport side panels overlay their content instead of docking.
   Keep a visible strip of the primary surface beside the panel. *)
let small_overlay_width viewport = viewport *. 0.74

let left_inner_width width viewport =
  max 0 (int_of_float (Float.round (if viewport<640. then small_overlay_width viewport else width))-1)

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
let try_open_pdf_annotation ?(open_pdf = Pdf_assets.open_block_ref) target : bool Js.Promise.t =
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
      open_pdf b;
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

let open_dialog name = Ui_services.dom_open_dialog name

let open_cards () =
  if Model.flashcards_enabled (Runtime.model ()) then
    Ui_services.dom_dispatch "ls:open-cards"

let toggle_cards () = Ui_services.dom_dispatch "ls:toggle-cards"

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
   journal/recycle/class changes) refresh the lists. *)
let page_set_tags =
  [ "page-membership"; "page-lookup"; "route-page"; "journals"
  ; "recycle-roots"; "class-tree" ]

let page_set_hits affected =
  affected = [] || List.exists (fun key ->
    Option.exists (fun tag -> List.mem tag page_set_tags) (Subs_state.key_tag key)) affected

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
      let sets_hit = page_set_hits affected in
      if sets_hit || navigation_hits affected (Runtime.signal_get st.favorites) then
        load_favorites repo st;
      if sets_hit || navigation_hits affected (Runtime.signal_get st.recents) then
        load_recents repo st;
      if sets_hit || navigation_hits affected
          (Option.to_list (Runtime.signal_get st.home_page)) then
        load_home_page repo st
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
        || old.page_hidden_tag_ids<>page.page_hidden_tag_ids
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
            page_hidden_tag_ids=page.page_hidden_tag_ids;
            page_tag_icons=page.page_tag_icons}) pages) in
  publish st.favorites;
  publish st.recents

let on_model st (m : Model.t) =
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
  if menu <> "" && not m.left_sidebar_open then Runtime.signal_set st.open_menu ""

let close_menu st = Runtime.signal_set st.open_menu ""

(* anchor for the graphs-selector dropdown — the trigger row's
   bottom-left corner (cljs popup-show! align :start) *)
(* cljs left_sidebar.cljs x-menu-content: right-click or the dots
   button on a favorites/recent row opens the unfavorite
   dropdown at the pointer *)
let on_doc_contextmenu st ev =
  match click_target "#left-sidebar .favorite-item [data-lp-ref]" ev with
  | Some el -> (
      prevent_default ev;
      match el.Ui_services.attr "data-lp-ref" with
      | Some target ->
          let ax, atop, abot = anchor_of_raw_target ev in
          open_lp_menu st ~target
            ~ax ~atop ~abot
      | None -> ())
  | None -> ()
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
      | None ->
          match click_target ".bullet-container" ev with
          | Some el -> el.Ui_services.attr "data-blockid"
          | None -> Option.bind (click_target "[data-lp-ref]" ev) (fun el -> el.Ui_services.attr "data-lp-ref")
    in
    Option.iter (fun ref_ -> prevent_default ev; open_ref_in_tab ref_) target

(* workspace tab gesture vocabulary — aligned with browsers/Obsidian:
   plain click navigates in place, mod+click opens a new tab, alt+click
   opens a split *)
let tab_modifier ~ctrl ~meta =
  Option.is_some !Layout_state.st_ref && (if Ui_services.env_is_mac () then meta else ctrl)

let activate_page_ref_gesture ~ctrl ~meta ~alt ref_ =
  if tab_modifier ~ctrl ~meta then open_ref_in_tab ref_
  else if alt then begin
    Page_ops.cancel_title_navigation ();
    Option.iter (fun layout -> Layout_state.open_split layout (Layout_model.Page ref_))
      !Layout_state.st_ref
  end else
    Page_ops.after_title_edit (fun () -> navigate_to_page ref_)

let activate_page_ref (ev : Ui_services.ev) ref_ =
  activate_page_ref_gesture ~ctrl:ev.ctrl ~meta:ev.meta ~alt:ev.alt ref_

(* native element presses reach the dispatcher through the render_inline
   hook *)
let () = Render_inline.page_ref_gesture_press := activate_page_ref_gesture

let on_doc_click ev =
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
      Option.iter (fun target ->
        match Pdf_assets.open_block_ref_in_new_window with
        | Some open_pdf when (ev.ctrl || (Ui_services.env_is_mac () && ev.meta))
                             && el.Ui_services.attr "data-pdf-annotation" = Some "true" ->
            Page_ops.cancel_title_navigation ();
            ignore (try_open_pdf_annotation ~open_pdf target)
        | _ -> activate_page_ref ev target) (page_ref_destination el)
  | None ->
      (* cljs left_sidebar.cljs: below the sm breakpoint a tap on a
         navigation target inside the open sidebar closes it *)
      if sm_breakpoint () && (model ()).Model.left_sidebar_open
         && click_target
              "#left-sidebar .sidebar-navigations .item, \
               #left-sidebar .favorites .bd, \
               #left-sidebar .recent .bd, #left-sidebar .nav-header" ev <> None
      then Runtime.send Action.Toggle_left_sidebar

(* Keyboard activations registered by rows whose press logic is a
   view-local closure (nav items navigate through hash side effects
   rather than a page ref). The row carries data-kb-action="<key>" and
   the handler invokes the same closure its press would — one code
   path, no duplicated navigation logic. *)
let kb_actions : (string, unit -> unit) Hashtbl.t = Hashtbl.create 8

let register_kb_action key f = Hashtbl.replace kb_actions key f

(* Keyboard activation for sidebar rows. Real buttons/links activate
   themselves through the browser; the retained rows are plain divs, so
   Enter/Space on a focused row must run the same navigation as its press. *)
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

let on_doc_keydown (ev : Ui_services.ev) =
  match ev.Ui_services.key with
  | Some k -> (
      match k with
      | "Enter"
        when Ui_services.env_native_block_controls ()
             && not (ev.composing || ev.default_prevented || ev.ctrl || ev.meta || ev.alt) ->
          (* The SDL host delivers keydown without the browser's anchor click. *)
          Option.iter (fun ref_ ->
            prevent_default ev;
            if not ev.repeat then activate_page_ref ev ref_)
            (Option.bind (page_ref_target ev) page_ref_destination)
      | "Enter" | " "
        when not (ev.composing || ev.default_prevented || ev.repeat || ev.ctrl || ev.meta || ev.alt) -> (
          match sidebar_kb_target ev with
          | Some (`Page ref_) ->
              prevent_default ev;
              activate_page_ref ev ref_;
              (* mirror the click path: below the sm breakpoint the open
                 sidebar is an overlay that must not cover the destination *)
              if sm_breakpoint () && (model ()).Model.left_sidebar_open then
                Runtime.send Action.Toggle_left_sidebar
          | Some (`Action f) ->
              prevent_default ev;
              f ();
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
  | Some st -> st
  | None ->
      let owner = (Signal.signal_owner (ms)) in
      let st =
        { favorites = Signal.state owner []
        ; home_page = Signal.state owner None
        ; favorite_drop = Signal.state owner None
        ; recents = Signal.state owner []
        ; nav_checked = Signal.state owner (nav_checked_of_storage ())
        ; nav_tag_uuids = Signal.state owner []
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
        ; viewport_w = Signal.state owner (Ui_services.dom_viewport_width ())
        }
      in
      st_ref := Some st;
      model_signal := Some ms;
      ignore (Signal.subscribe ~emit_initial:false ms (on_model st));
      Ui_services.dom_on_document_event "click" on_doc_click;
      Ui_services.dom_on_document_event "auxclick" on_doc_auxclick;
      Ui_services.dom_on_document_event ~capture:true "contextmenu" (on_doc_contextmenu st);
      Ui_services.dom_on_document_event "keydown" on_doc_keydown;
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
