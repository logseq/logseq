(* Reactive layout state — the owner of the workspace tree.

   The pure model lives in Layout_model; this module applies mutations,
   loads pane content, and persists the layout document per graph in
   localStorage. Effects never live in the model.

   Pane content reuse: a leaf payload resolves to a Sidebar_state.item
   through the pane loaders, and editing scopes
   register per pane — every pane is independently editable through the
   existing block-source machinery. *)

module L = Layout_model

let storage_key repo = "ls-layout-state-v2-" ^ repo

(* Where the panes would go if the current drag ended now. *)
type preview = {
  carried : L.id option; (* a pane of this workspace, [None] for a tab *)
  index : int;
}

type t = {
  layout : L.t Signal.state;
  preview : preview option Signal.state;
  (* Survives a remount, so a tab switch has its geometry on the first frame. *)
  canvas_width : int Signal.state;
  canvas_height : int Signal.state;
  (* content generation: bumped when async item loads land, so views
     re-render even though the tree itself did not change *)
  gen : int Signal.state;
  mutable repo : string option;
  mutable last_synced_route : Model.route option;
  mutable enabled : bool;
  mutable restore_pending : bool;
  (* Last layout read or written by this tab. A live leaf may already
     contain an offset captured while the debounced save is pending. *)
  mutable persisted_layout : L.t;
}

let st_ref : t option ref = ref None
let workspace_epoch = ref ""
let workspace_token () = !workspace_epoch
let workspace_key n = !workspace_epoch ^ "/" ^ string_of_int n
let model_signal : Model.t Signal.signal option ref = ref None

(* ---------- persistence ---------- *)

let structural_fingerprint layout =
  L.serialize (L.without_scrolls layout)

let without_pickers (layout : L.t) =
  let strip = L.dismiss_previews (fun leaf -> leaf.payload = Core_plugins.picker) in
  { layout with workspaces = List.map strip layout.workspaces }

let persist_now st =
  match st.repo with
  | Some repo when st.enabled && not st.restore_pending ->
      let layout = without_pickers (Runtime.signal_get st.layout) in
      Ui_services.storage_set (storage_key repo) (L.serialize layout);
      st.persisted_layout <- layout
  | _ -> ()

(* mutations can arrive per-pointer-move (floating drags, divider
   resizes) — serializing the whole tree into localStorage on every one
   of them would dominate the gesture, so writes coalesce: the first
   mutation schedules the flush, later ones only dirty it *)
let persist_dirty = ref false
let persist_scheduled = ref false

let persist st =
  match st.repo with
  | Some _ when st.enabled && not st.restore_pending ->
      persist_dirty := true;
      if not !persist_scheduled then begin
        persist_scheduled := true;
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               persist_scheduled := false;
               if !persist_dirty then begin
                 persist_dirty := false;
                 persist_now st
               end)
             250)
      end
  | _ -> persist_now st

(* synchronous flush for callers that must know the layout hit storage
   before they mutate other keys — the debounced path would otherwise
   leave a window where neither side is durable *)
let flush_persist st =
  persist_dirty := false;
  persist_now st

(* Only one pane owns the route, editor viewport and main scroller.
   A floating pane can have focus outside the document tree. *)
let main_leaf_id layout =
  let w = L.active layout in
  let id = w.focus in
  let leaves = L.leaves w.root in
  if List.exists (fun (leaf : L.leaf) -> leaf.leaf_id = id) leaves
  then id else (List.hd leaves).leaf_id

(* Browser/terminal panes may receive input focus, but they have no hash
   route. The visible non-tool pane remains the route owner so focusing a
   tool neither rewrites the route nor lets the next route sync replace the
   tool with the fallback journal. *)
let route_leaf_in layout =
  let leaves = L.leaves (L.active layout).root in
  let main = main_leaf_id layout in
  let routable (leaf : L.leaf) = not (Core_plugins.owns_pane leaf.payload) in
  match List.find_opt (fun (leaf : L.leaf) -> leaf.leaf_id = main && routable leaf) leaves with
  | Some _ as leaf -> leaf
  | None ->
      let owner = (L.active layout).route_owner in
      match List.find_opt (fun (leaf : L.leaf) -> Some leaf.leaf_id = owner && routable leaf) leaves with
      | Some _ as leaf -> leaf
      | None -> List.find_opt routable leaves

let route_target layout =
  Option.map (fun (leaf : L.leaf) -> leaf.leaf_id) (route_leaf_in layout)

let route_owner_id layout =
  Option.value (route_target layout) ~default:(main_leaf_id layout)

let scroller_dom_id layout leaf_id =
  if leaf_id = main_leaf_id layout then "main-content-container"
  else Printf.sprintf "pscroll-%d" leaf_id

let capture_scroll_values layout =
  let read home acc leaf_id =
    match L.find_leaf_in layout leaf_id, Ui_services.dom_by_id (scroller_dom_id layout leaf_id) with
    | Some leaf, Some el when el.Ui_services.connected () ->
        let px = el.Ui_services.scroll_top () in
        { L.su_home = home; su_leaf = leaf; su_offset = px } :: acc
    | _ -> acc
  in
  let w = L.active layout in
  let workspace = w.L.ws_id in
  let l1 = List.fold_left (read workspace) [] (List.map (fun (lf : L.leaf) -> lf.L.leaf_id) (L.all_leaves layout)) in
  List.fold_left (read workspace) l1 (List.map (fun (f : L.floating) -> f.flo_leaf.L.leaf_id) w.L.floating)

let capture_scrolls_layout layout =
  List.fold_left
    (fun l u -> L.set_scroll l u.L.su_leaf.L.leaf_id u.L.su_offset)
    layout (capture_scroll_values layout)

let capture_scrolls st =
  let layout = Runtime.signal_get st.layout in
  let captured = capture_scrolls_layout layout in
  if captured != layout then Runtime.signal_set st.layout captured

(* Reload/unload is the one place where there is no later structural
   mutation to capture the wheel position. Read the live scrollers and write
   localStorage synchronously without scheduling a render. *)
let capture_and_flush_scrolls st =
  let layout = Runtime.signal_get st.layout in
  let values = capture_scroll_values layout in
  let captured =
    List.fold_left
      (fun l u -> L.set_scroll l u.L.su_leaf.L.leaf_id u.L.su_offset)
      layout values
  in
  if captured != layout then Signal.set st.layout captured;
  match st.repo with
  | Some repo when st.enabled && not st.restore_pending ->
      let key = storage_key repo in
      let write_current () = flush_persist st in
      (match Ui_services.storage_get key with
       | Some text -> (
           match L.deserialize text with
           | Some latest ->
               let previous = st.persisted_layout in
               let baseline = structural_fingerprint previous in
               let external_structural_edit =
                 structural_fingerprint latest <> baseline
               in
               let current_structural_edit =
                 structural_fingerprint (without_pickers captured) <> baseline
               in
               if external_structural_edit || not current_structural_edit then begin
                 (* Another browser tab owns the newest structure, or this tab
                    only scrolled. In either case an unload write must not
                    replace workspace membership or navigation history with
                    this tab's older tree. Copy only scroll offsets whose
                    workspace, leaf and visit still match. *)
                 let merged = L.merge_scroll_values ~previous values latest in
                 let merged_text = L.serialize merged in
                 if merged_text <> text then Ui_services.storage_set key merged_text
               end else
                 (* This tab alone diverged structurally, so its complete
                    tree is still the only representation of that edit. *)
                 write_current ()
           | None -> write_current ())
       | None -> write_current ())
  | _ -> flush_persist st

let apply ?(save = persist) st (f : L.t -> L.t) =
  capture_scrolls st;
  let before = Runtime.signal_get st.layout in
  let after = f before in
  let w = L.active after in
  let layout =
    if before.active_ws <> after.active_ws then after
    else match L.find_leaf w.focus w.root with
      | Some leaf when Core_plugins.owns_pane leaf.payload ->
          let owner = match route_target before with Some _ as id -> id | None -> w.route_owner in
          let owner = Option.bind owner (fun id ->
            if List.exists (fun (l : L.leaf) -> l.leaf_id = id) (L.workspace_leaves w)
            then Some id else None) in
          L.set_route_owner after owner
      | _ -> L.set_route_owner after None in
  Runtime.signal_set st.layout layout;
  save st

let restore st repo =
  st.repo <- Some repo;
  st.restore_pending <- true;
  let layout =
    match Ui_services.storage_get (storage_key repo) with
    | Some text -> (
        match L.deserialize text with
        | Some l -> without_pickers l
        | None -> L.empty ())
    | None -> L.empty ()
  in
  Runtime.signal_set st.layout layout;
  st.restore_pending <- false;
  st.persisted_layout <- layout;
  persist st

let payload_of_route (r : Model.route) =
  match r with
  (* route page names are already decoded by Router.parse_path —
     decoding again breaks literal percent signs in page names *)
  | Model.Page name ->
      (match Ui_services.nav_hash_query_param "anchor" with
       | Some anchor -> Some (L.Anchored_page (name, anchor))
       | None -> Some (L.Page name))
  | Model.Page_block (name, _) -> Some (L.Page name)
  | Model.Block_zoom name -> Some (L.Page name)
  | Model.Home | Model.Journals -> Some L.Home
  | Model.Plugin_page id -> Some (L.Plugin (id, None))
  | Model.Library -> Some (L.Page "Library")
  | Model.File path -> Some (L.File path)
  | Model.All_pages -> Some (L.Screen All_pages)
  | Model.All_graphs -> Some (L.Screen All_graphs)
  | Model.Import -> Some (L.Screen Import)
  | Model.Settings -> Some (L.Screen Settings)
  | Model.Plugins -> Some (L.Screen Plugins)
  | Model.Login -> Some (L.Screen Login)
  | Model.Bug_report -> Some (L.Screen Bug_report)
  | Model.Bug_report_clipboard -> Some (L.Screen Bug_report_clipboard)
  | Model.Not_found _ -> None

let current_payload st =
  let layout = Runtime.signal_get st.layout in
  Option.map (fun (leaf : L.leaf) -> leaf.payload) (route_leaf_in layout)

(* Both document kinds use #/page/<uuid>. Keep the resolved block payload
   when its own hash comes back through the router. *)
let represents current routed =
  match current, routed with
  | L.Block uuid, L.Page name -> uuid = name && Wire.is_canonical_uuid_string uuid
  | _ -> current = routed

(* When the tab already points at the requested destination the router
   is displaying an existing visit, e.g. after a tab switch or Back. *)
let shows st route =
  match route with
  (* The parent's page payload does not represent a heading deep link:
     the link resolves into a distinct block zoom. *)
  | Model.Page_block _ -> false
  | _ -> (
      match payload_of_route route with
      | Some payload -> Option.exists (fun current -> represents current payload) (current_payload st)
      | None -> false)

let editing_scope id = Editor_state.pane_scope_prefix ^ string_of_int id

let focused_split route =
  Option.bind !st_ref (fun st ->
    let layout = Runtime.signal_get st.layout in
    if L.tiled (L.active layout) && shows st route then L.find_leaf_in layout (route_owner_id layout)
    else None)

let owns_editor route =
  match focused_split route, Editor_state.editing () with
  | Some leaf, Some e when e.scope = editing_scope leaf.leaf_id ->
      Option.is_some (Editor_state.find_in (Editor_state.blocks_in_scope e.scope) e.uuid)
  | _ -> false

(* The pane that renders blocks under [scope]. *)
let pane_of_scope scope =
  let prefix = Editor_state.pane_scope_prefix in
  if Editor_state.is_pane_scope scope then
    int_of_string_opt (String.sub scope (String.length prefix)
      (String.length scope - String.length prefix))
  else None

(* A press in another pane selects there and moves the route with it. *)
let owns_selection route =
  match focused_split route with
  | Some leaf when Editor_state.ready () ->
      let scope = Editor_state.selection_scope () in
      let blocks = Editor_state.blocks_in_scope scope in
      scope = editing_scope leaf.leaf_id
      && List.exists (fun uuid -> Option.is_some (Editor_state.find_in blocks uuid))
           (Option.to_list (Editor_state.anchor ())
            @ Editor_state.String_set.elements (Editor_state.selected ()))
  | _ -> false

let single_pane layout = L.leaf_count layout = 1

(* Only an explicit route request may bring a document back into view.
   Boot or background refresh must leave tool-only workspaces alone. *)
let ensure_route_target st route =
  let layout = Runtime.signal_get st.layout in
  match payload_of_route route with
  | Some payload when st.enabled && route_target layout = None ->
      let w = L.active layout in
      let documents = List.filter (fun (m : L.minimized) ->
        not (Core_plugins.owns_pane m.pane.payload)) w.minimized in
      let previous = List.find_opt (fun (m : L.minimized) ->
        Some m.pane.leaf_id = w.route_owner) documents in
      apply ~save:flush_persist st (fun current ->
        match previous, documents with
        | Some m, _ | _, m :: _ ->
            let id = m.pane.leaf_id in
            L.navigate (L.restore_leaf current id) id payload
        | None, [] -> L.split_leaf current (main_leaf_id current) L.H payload)
  | _ -> ()

let sync_pane_from_route st route =
  st.last_synced_route <- Some route;
  match payload_of_route route with
  | Some payload -> (
      let layout = Runtime.signal_get st.layout in
      match route_leaf_in layout with
      | Some leaf when not (represents leaf.payload payload) ->
          apply ~save:flush_persist st (fun l -> L.navigate l leaf.leaf_id payload)
      | _ -> ())
  | _ -> ()

let nav_hash_of_payload payload =
  match payload with
  | L.Page name | L.Block name -> Some ("#/page/" ^ Ui_services.uri_encode_component name)
  | L.Anchored_page (name, anchor) ->
      Some ("#/page/" ^ Ui_services.uri_encode_component name ^
            "?anchor=" ^ Ui_services.uri_encode_component anchor)
  | L.Home -> Some "#/journals"
  | L.Plugin _ when Core_plugins.owns_pane payload -> None
  | L.Plugin (id, _) -> Some ("#/plugin/" ^ Ui_services.uri_encode_component id)
  | L.File path -> Some ("#/file/" ^ Ui_services.uri_encode_component path)
  | L.Screen screen -> Some ("#/" ^ L.screen_path screen)
  | _ -> None

let route_hash ~initial st =
  Option.bind (current_payload st) (function
    | L.Home when initial -> None (* let the graph resolve its configured home *)
    | L.Screen All_graphs when initial ->
        None (* the graph chooser is not a restorable in-graph destination *)
    | payload -> Option.map Runtime.nav_hash (nav_hash_of_payload payload))

let current_hash ?(initial = false) st =
  let layout = Runtime.signal_get st.layout in
  let focused = L.find_leaf_in layout (main_leaf_id layout) in
  if not initial && Option.exists (fun (leaf : L.leaf) -> Core_plugins.owns_pane leaf.payload) focused
  then None else route_hash ~initial st

(* Compare against the requested hash. A different tab may still be
   loading while the committed route already matches the incoming tab. *)
let follow_main_leaf st =
  Option.iter Ui_services.nav_set_hash (current_hash st)

let canonicalize_page st uuid =
  apply ~save:flush_persist st (fun l -> L.replace_payload l (route_owner_id l) (L.Page uuid))

let discard_current st =
  apply ~save:flush_persist st (fun l -> L.discard_current l (route_owner_id l));
  current_hash st

(* ---------- public mutations ---------- *)

let leaf_of_focus st = (L.active (Runtime.signal_get st.layout)).L.focus

(* write the leaf's model scroll offset into its live scroller once the
   content has had a chance to render — at navigate time the scroller is
   still empty, so retry on deferred beats until the offset sticks *)
let anchor_scroll ~committed st leaf_id (leaf : L.leaf) =
  let px = leaf.L.scroll in
  (* A later navigation may reuse the same scroller. Stop retrying when
     the graph, workspace, leaf history or saved position changes. *)
  let visit () =
    let layout = Runtime.signal_get st.layout in
    st.repo, layout.L.active_ws, L.find_leaf_in layout leaf_id
  in
  let owner = visit () in
  let rec attempt delay n =
    if n > 0 then
      ignore
        (Ui_services.timers_timeout
           (fun () ->
             if visit () = owner then begin
               let layout = Runtime.signal_get st.layout in
               match Ui_services.dom_by_id (scroller_dom_id layout leaf_id) with
               | Some el when el.Ui_services.connected () ->
                   (* During hydration the range may only cover a prefix of the
                      page. Writing a clamped offset would visit every partial
                      bottom. Only clamp on the last try if content shrank. *)
                   (* The journal feed loads the next batch only when
                      scrolling near the bottom of the current batch. *)
                   let clamp = n = 1 || leaf.L.payload = L.Home in
                   el.Ui_services.set_scroll_top ~clamp px;
                   if Float.abs (el.Ui_services.scroll_top () -. px) > 4. then attempt 60 (n - 1)
               | _ -> attempt 60 (n - 1)
             end)
           delay)
  in
  (* A committed route can restore on the next turn, after the view flush.
     Route data and virtualized rows can still be arriving when the route
     commits. Keep retrying long enough for the initial reload render. *)
  attempt (if committed then 0 else 60) 40

type scroll_restore_context =
  | Fresh_route_commit
  | Stored_position

(* A stored visit owns even a zero offset: it can mean that the user
   deliberately returned to the top. Only a fresh route commit treats zero
   as ambiguous, because an anchored navigation starts at zero before its
   block reveal runs. *)
let restores_scroll context payload px =
  match context, payload with
  | Fresh_route_commit, L.Anchored_page _ -> px > 0.5
  | _ -> true

let anchor_leaf ?(committed = false) st leaf_id =
  match L.find_leaf_in (Runtime.signal_get st.layout) leaf_id with
  | Some leaf
    when restores_scroll Stored_position leaf.L.payload leaf.L.scroll ->
      anchor_scroll ~committed st leaf_id leaf
  | _ -> ()

(* The route restores the scroller of a lone page when it commits. Every
   other pane restores its own. *)
let restores_itself layout leaf_id =
  leaf_id <> main_leaf_id layout || L.tiled (L.active layout)

let pane_loaded st leaf_id =
  let layout = Runtime.signal_get st.layout in
  if restores_itself layout leaf_id then
    match L.find_leaf_in layout leaf_id with
    | Some leaf when leaf.L.scroll > 0.5 -> anchor_leaf ~committed:true st leaf_id
    | _ -> ()

let anchor_workspace ?(only = Fun.const true) st =
  let layout = Runtime.signal_get st.layout in
  let w = L.active layout in
  List.iter (fun (leaf : L.leaf) -> if only leaf.leaf_id then anchor_leaf st leaf.leaf_id)
    (L.leaves w.L.root);
  List.iter (fun (f : L.floating) -> anchor_leaf st f.flo_leaf.L.leaf_id) w.L.floating

(* The router commits after the route data has been published. That is the
   earliest point at which a reloaded route owns enough content for its
   saved scroll offset to stick; retrying in anchor_scroll covers the rest
   of the virtualized render. *)
let route_committed ?(context = Fresh_route_commit) st route =
  match payload_of_route route with
  (* Every pane of a split has its own scroller, which moving focus keeps. *)
  | Some _ when Option.is_some (focused_split route) -> ()
  | Some payload when current_payload st = Some payload ->
      let layout = Runtime.signal_get st.layout in
      let leaf_id = route_owner_id layout in
      let restore =
        match L.find_leaf_in layout leaf_id with
        | Some leaf -> restores_scroll context payload leaf.L.scroll
        | None -> false
      in
      (* An anchored visit names an explicit block target. Navigation_reveal
         starts before the route commit and can scroll the virtualized outline
         during the restoration retry window; restoring a new visit's zero
         offset must not pull that target back offscreen. A nonzero offset is
         user-owned scroll state and still restores normally. *)
      if restore then anchor_leaf ~committed:true st leaf_id
  | _ -> ()

(* Workspace history is persisted before the router sees the new hash.
   Check the outgoing draft before changing the active tab or leaf. *)
let before_navigation st change =
  match Runtime.route () with
  | Model.File path when path = Sdk_config.config_path ->
      let repo = Runtime.repo () and active = (Runtime.signal_get st.layout).active_ws in
      ignore (!(Editor_state.commit_route_draft) ()
        |> Js.Promise.then_ (fun () ->
          if Runtime.repo () = repo && Runtime.route () = Model.File path
             && (Runtime.signal_get st.layout).active_ws = active then change ();
          Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))
  | _ -> change ()

let before_leaf_navigation st leaf_id change =
  if leaf_id = main_leaf_id (Runtime.signal_get st.layout) then
    before_navigation st change
  else change ()

let restore_visit st leaf_id =
  let layout = Runtime.signal_get st.layout in
  if restores_itself layout leaf_id then begin
    anchor_leaf st leaf_id;
    (* History and workspace restoration explicitly select a document
       even when the focused tool itself has no URL. *)
    if leaf_id = main_leaf_id layout || leaf_id = route_owner_id layout then
      Option.iter Ui_services.nav_set_hash (route_hash ~initial:false st)
  end else match current_payload st, current_hash st, Runtime.route () with
    | Some (L.Page name | L.Anchored_page (name, _)), Some hash, Model.Page displayed
      when name = displayed ->
        (* A different anchor on the same page may skip route commit.
           Restore the stored visit, including a deliberate zero. *)
        anchor_leaf st leaf_id;
        Ui_services.nav_set_hash hash
    | _, Some hash, _ when hash <> Ui_services.nav_hash () ->
        (* The outgoing route still owns the shared viewport. The new
           route will restore its own scroll position on commit. *)
        Ui_services.nav_set_hash hash
    | _ -> anchor_leaf st leaf_id

let focus_control selector =
  ignore (Ui_services.timers_timeout (fun () ->
    Option.iter (fun (el : Ui_services.el) -> el.focus ()) (Ui_services.dom_query selector)) 0)

let focus_destination layout fallback =
  let id = main_leaf_id layout in
  match L.find_leaf_in layout id with
  | Some {payload = L.Terminal _; _} -> focus_control (Printf.sprintf "#terminal-%d" id)
  | Some {payload = L.Browser _; _} when Option.is_some fallback ->
      focus_control (Printf.sprintf "#browser-%d-address" id)
  | _ -> Option.iter focus_control fallback

let reveal_workspace st =
  let layout = Runtime.signal_get st.layout in
  let main = main_leaf_id layout in
  anchor_workspace ~only:(( <> ) main) st;
  restore_visit st main;
  focus_destination layout None

let visit_history move st leaf_id = before_leaf_navigation st leaf_id (fun () ->
  apply ~save:flush_persist st (fun l -> move l leaf_id);
  restore_visit st leaf_id)

let go_back = visit_history L.go_back
let go_fwd = visit_history L.go_fwd

(* A page keeps its folded blocks when it becomes a pane. *)
let carry_folds before after =
  let was = L.active before and now = L.active after in
  if L.tiled now && not (L.tiled was) then
    List.iter (fun (leaf : L.leaf) ->
      Editor_state.copy_collapse ~from:"main" ~into:(editing_scope leaf.leaf_id))
      (L.leaves was.root)

let commit ?focus st change =
  let layout = Runtime.signal_get st.layout in
  carry_folds layout (change layout);
  apply ~save:flush_persist st change;
  follow_main_leaf st;
  anchor_workspace st;
  focus_destination (Runtime.signal_get st.layout) focus

let change_panes ?focus st change = before_navigation st (fun () -> commit ?focus st change)

(* Installed by Pane_items: resolve the documents a layout is about to show,
   so panes arrive with their content instead of a spinner. *)
let prepare : (L.t -> (unit -> unit) -> unit) ref = ref (fun _ ready -> ready ())

let arrange ?(move = Pane_driver.Arrange) ?focus st change =
  before_navigation st (fun () ->
    let origin = Runtime.signal_get st.layout in
    let repo = st.repo in
    !prepare (change origin) (fun () ->
      let current = Runtime.signal_get st.layout in
      if st.repo = repo && current.active_ws = origin.active_ws then
        (Pane_driver.current ()).transition move (fun () -> commit ?focus st change)))

let main_focus = "#main-content-container"

let splittable (leaf : L.leaf) =
  match leaf.payload with
  | Page _ | Anchored_page _ | Home | Block _ | Browser _ | Terminal _ -> true
  | Plugin _ -> leaf.payload <> Core_plugins.picker
  | _ -> false

let can_split (w : L.workspace) =
  Option.exists splittable (L.find_leaf w.focus w.root)

let is_split (w : L.workspace) =
  match w.root with L.Split _ -> true | L.Leaf _ -> w.minimized <> []

let split_trigger = "#split-add"

let open_split st payload =
  let w = L.active (Runtime.signal_get st.layout) in
  if st.enabled && can_split w then arrange st (fun l -> L.split_leaf ~balance:(payload <> Core_plugins.picker) l w.focus L.H payload)

(* A new row to edit once its pane shows it. *)
let edit_when_shown : string option ref = ref None

(* Tables open their rows beside themselves. A screen that cannot split
   shows the row in its place. *)
let open_beside ?(edit = false) uuid =
  Option.iter (fun st ->
    if st.enabled && can_split (L.active (Runtime.signal_get st.layout)) then begin
      if edit then edit_when_shown := Some uuid;
      open_split st (L.Page uuid)
    end else begin
      Runtime.mark_nav ();
      Ui_services.nav_set_hash
        (Runtime.nav_hash ("#/page/" ^ Ui_services.uri_encode_component uuid))
    end) !st_ref

let pick_split st = open_split st Core_plugins.picker

let workspace_height st layout =
  let height = Runtime.signal_get st.canvas_height in
  max 0 (if single_pane layout then height else height - Pane_motion.workspace_inset)

(* A pane splits downward while both halves stay usable. *)
let can_split_down st id =
  let layout = Runtime.signal_get st.layout in
  let root = (L.active layout).root in
  let height = float (workspace_height st layout) in
  Option.exists splittable (L.find_leaf id root) &&
  List.exists (fun (column, _) ->
    let rows = L.rows column in
    List.exists2 (fun ((leaf : L.leaf), _) h ->
      leaf.leaf_id = id && h >= 2. *. Pane_motion.min_row +. Pane_motion.gap)
      rows (Pane_motion.heights ~height (List.map snd rows))) (L.fractions root)

let split_down st id =
  if st.enabled && can_split_down st id then
    arrange st (fun l -> L.split_leaf l id L.V Core_plugins.picker)

let finish_split st id destination =
  let change layout =
    match L.find_leaf_in layout id with
    | Some leaf when leaf.payload = Core_plugins.picker ->
        (match destination with
         | Some payload -> L.accept_split layout id payload
         | None ->
             let dismiss (w : L.workspace) =
               if w.ws_id = layout.active_ws then
                 L.dismiss_previews (fun leaf -> leaf.leaf_id = id) w
               else w in
             { layout with workspaces = List.map dismiss layout.workspaces })
    | _ -> layout in
  match destination with
  | Some _ -> commit st change
  | None -> arrange ~focus:split_trigger st change

let joinable layout id =
  can_split (L.active layout) && id <> layout.L.active_ws &&
  List.exists (fun (w : L.workspace) -> w.ws_id = id && can_split w && w.floating = [])
    layout.workspaces

let join_workspace ?move ?index st id =
  if joinable (Runtime.signal_get st.layout) id then
    arrange ?move st (fun l -> L.join_workspace ?index l id)

let separate_workspace st id =
  if (Runtime.signal_get st.layout).active_ws = id then
    change_panes st (fun l -> L.separate_workspace l id)
  else apply ~save:flush_persist st (fun l -> L.separate_workspace l id)

let extract_leaf ?before st id =
  change_panes ~focus:main_focus st (fun l -> L.extract_leaf ?before l id)

let with_widths layout sizes =
  L.with_columns layout
    (List.map2 (fun column w -> column, w +. Pane_motion.gap) (List.map fst (L.fractions (L.active layout).root)) sizes)

(* A minimized pane remembers a column, so a stacked pane stays in place. *)
let can_minimize layout id =
  L.column_count layout > 1 && not (L.is_stacked layout id)

let minimize_leaf st id =
  if can_minimize (Runtime.signal_get st.layout) id then
    arrange ~move:(Pane_driver.Minimize id) ~focus:main_focus st (fun layout ->
      (* A pane at its minimum already takes more than its saved share.
         Transfer its displayed width, just as a divider drag would. *)
      let width = float (Runtime.signal_get st.canvas_width - 2 * Pane_motion.workspace_inset) in
      let shares = List.map snd (L.fractions (L.active layout).root) in
      let sizes = Pane_motion.widths ~width shares in
      let layout =
        if List.length shares > 2 && List.mem Pane_motion.min_pane sizes
        then with_widths layout sizes else layout in
      L.minimize_leaf layout id)

let restore_leaf st id =
  arrange ~move:(Pane_driver.Restore id) ~focus:main_focus st (fun l -> L.restore_leaf l id)

let equalize st = arrange st L.equalize

let move_leaf st id index = arrange st (fun l -> L.move_leaf l id index)

let shift_leaf st id offset =
  let layout = Runtime.signal_get st.layout in
  Option.iter (fun index ->
    (* A stacked pane leaves its stack for a new column beside it. *)
    let stacked = L.is_stacked layout id in
    let target = if stacked then max index (index + offset) else index + offset in
    if stacked || target >= 0 && target < L.column_count layout then move_leaf st id target)
    (L.column_index layout id)

let close_leaf st leaf_id =
  let layout = Runtime.signal_get st.layout in
  match L.find_leaf leaf_id (L.active layout).root with
  | Some leaf when leaf.payload = Core_plugins.picker -> finish_split st leaf_id None
  | _ when List.length (L.workspace_leaves (L.active layout)) > 1 ->
      let focus = match List.filter (fun (l : L.leaf) -> l.leaf_id <> leaf_id)
          (L.leaves (L.active layout).root) with
        | [leaf] when leaf.payload = Core_plugins.picker ->
            "#split-search-" ^ string_of_int leaf.leaf_id
        | _ -> main_focus in
      arrange ~focus st (fun l -> L.close_leaf_real l leaf_id)
  | _ -> ()

let reveal_pane id =
  Option.iter (fun (el : Ui_services.el) -> el.scroll_into_view_nearest ())
    (Ui_services.dom_by_id (Printf.sprintf "leaf-%d" id))

let focus st leaf_id =
  let layout = Runtime.signal_get st.layout in
  if main_leaf_id layout <> leaf_id then begin
    (* Returning from a tool to its route owner only changes focus. Reloading
       the same outline can supersede a drop that is about to update it. *)
    let change l = L.focus_leaf l leaf_id in
    if route_target layout = Some leaf_id && shows st (Runtime.route ()) then
      apply ~save:flush_persist st change
    else change_panes st change;
    if L.leaf_count layout > 2 then reveal_pane leaf_id
  end

let focus_pane_offset st offset ~switch =
  before_navigation st (fun () ->
    let layout = Runtime.signal_get st.layout in
    if L.leaf_count layout > 1 then begin
      let source = main_leaf_id layout in
      apply ~save:flush_persist st (fun l -> L.focus_offset l offset);
      let next = Runtime.signal_get st.layout in
      let target = main_leaf_id next in
      let navigating = Option.exists (( <> ) (Ui_services.nav_hash ())) (current_hash st) in
      let restoring = switch ~source ~target ~navigating in
      follow_main_leaf st;
      if not restoring then focus_destination next (Some main_focus);
      reveal_pane target
    end)

(* Direct manipulation follows the pointer without motion. *)
let set_widths st sizes =
  let layout = Runtime.signal_get st.layout in
  if L.column_count layout = List.length sizes then begin
    Runtime.signal_set st.layout (with_widths layout sizes);
    persist st
  end

let set_ratio st split_id ratio =
  Runtime.signal_set st.layout (L.set_ratio (Runtime.signal_get st.layout) split_id ratio);
  persist st

(* The columns on screen, with a stand-in for a tab that hovers over them. *)
let incoming = -1

let columns (layout : L.t) preview =
  let view layout = List.map (fun (column, share) ->
      List.map (fun ((l : L.leaf), row) -> l.leaf_id, row) (L.rows column), share)
      (L.fractions (L.active layout).root) in
  let insert index item list = List.take index list @ (item :: List.drop index list) in
  match preview with
  | None -> view layout
  | Some { carried = Some id; index } -> view (L.move_leaf layout id index)
  | Some { carried = None; index } ->
      let columns = view layout in
      let share = 1. /. float (List.length columns + 1) in
      insert index ([ incoming, 1. ], share)
        (List.map (fun (rows, f) -> rows, f *. (1. -. share)) columns)

let show_preview st preview =
  if Runtime.signal_get st.preview <> preview then
    let move = match preview, Runtime.signal_get st.preview with
      | Some { carried = Some _; _ }, _ | None, Some { carried = Some _; _ } -> Pane_driver.Carry
      | _ -> Make_room in
    (Pane_driver.current ()).transition move (fun () -> Runtime.signal_set st.preview preview)

let set_scroll st leaf_id px =
  (* scroll position writes must not re-render: mutate the signal value
     in place through the normal setter but skip the generation bump —
     persistence happens on the next mutation *)
  Runtime.signal_set st.layout
    (L.set_scroll (Runtime.signal_get st.layout) leaf_id px)

let open_floating st payload ~x ~y ~w ~h =
  apply st (fun l -> L.open_floating l payload ~x ~y ~w ~h)

let close_floating st flo_id = apply st (fun l -> L.close_floating l flo_id)

let raise_floating st flo_id = apply st (fun l -> L.raise_floating l flo_id)

let history_owner layout =
  let id = main_leaf_id layout in
  match L.find_leaf_in layout id with
  | Some leaf when Core_plugins.is_handbook leaf.payload -> id
  | _ -> route_owner_id layout

let can_back layout = L.can_back layout (history_owner layout)
let can_fwd layout = L.can_fwd layout (history_owner layout)

let nav_back st =
  let layout = Runtime.signal_get st.layout in
  let mid = history_owner layout in
  if L.can_back layout mid then go_back st mid

let nav_fwd st =
  let layout = Runtime.signal_get st.layout in
  let mid = history_owner layout in
  if L.can_fwd layout mid then go_fwd st mid

(* ---------- workspaces ---------- *)

let open_in_new_workspace st payload =
  if not st.enabled then
    change_panes st (fun layout -> L.navigate layout (main_leaf_id layout) payload)
  else before_navigation st (fun () ->
  apply ~save:flush_persist st (fun l -> L.open_workspace l payload);
  follow_main_leaf st)

let open_handbook destination =
  match !st_ref with
  | Some st when st.enabled && Option.is_some st.repo ->
      let w = L.active (Runtime.signal_get st.layout) in
      let payload = match destination with
        | None -> Core_plugins.help
        | Some key -> Core_plugins.handbook key in
      (match List.find_opt (fun (leaf : L.leaf) -> Core_plugins.is_handbook leaf.payload)
               (L.workspace_leaves w) with
       | None -> if can_split w then open_split st payload else open_in_new_workspace st payload
       | Some leaf ->
           let id = leaf.leaf_id in
           let visit l = match destination with
             | None -> l
             | Some _ -> L.navigate l id payload in
           if Option.is_none (L.find_leaf id w.root) then
             arrange ~move:(Pane_driver.Restore id) st (fun l -> visit (L.restore_leaf l id))
           else begin
             change_panes st (fun l -> visit (L.focus_leaf l id));
             reveal_pane id
           end);
      true
  | _ -> false

let visit_handbook st id ~query key =
  visit_history (fun l id ->
    let leaf = Option.get (L.find_leaf_in l id) in
    let from = match leaf.payload with
      | L.Plugin ("logseq.handbook", Some path) ->
          let path = List.hd (String.split_on_char '?' path) in
          Core_plugins.handbook (if query = "" then path else path ^ "?" ^ query)
      | L.Plugin ("logseq.handbook", None) -> Core_plugins.help
      | _ -> invalid_arg "Expected a Help pane" in
    L.navigate (L.replace_payload l id from) id (Core_plugins.handbook key)) st id

let new_workspace st =
  if st.enabled then before_navigation st (fun () ->
    apply ~save:flush_persist st (fun l ->
      match L.find_leaf_in l (main_leaf_id l) with
      | Some { payload = L.Terminal _; _ } ->
          L.open_workspace l (L.Terminal (Ui_services.env_random_uuid ()))
      | _ -> L.new_workspace l);
    focus_destination (Runtime.signal_get st.layout) None)

let switch_workspace st ws_id = before_navigation st (fun () ->
  apply ~save:flush_persist st (fun l -> L.switch_workspace l ws_id);
  reveal_workspace st)

let close_workspace st ws_id =
  let active = (Runtime.signal_get st.layout).active_ws in
  let close () =
    apply ~save:flush_persist st (fun l -> L.close_workspace l ws_id);
    if active <> (Runtime.signal_get st.layout).active_ws then begin
      (* Closing a tab can reveal another visit to the same URL. The
         router will not commit again when the hash stays unchanged. *)
      reveal_workspace st
    end
  in
  if active = ws_id then before_navigation st close else close ()

let reorder_workspace st ws_id before_id = apply st (fun l -> L.reorder_workspace l ws_id before_id)

let cycle_workspace st dir =
  let layout = Runtime.signal_get st.layout in
  let ids = List.map (fun (w : L.workspace) -> w.L.ws_id) layout.L.workspaces in
  if List.length ids > 1 then begin
    let rec find_idx i = function
      | x :: _ when x = layout.L.active_ws -> i
      | _ :: rest -> find_idx (i + 1) rest
      | [] -> 0
    in
    let n = List.length ids in
    let next = (((find_idx 0 ids + dir) mod n) + n) mod n in
    switch_workspace st (List.nth ids next)
  end

(* browser/Obsidian vocabulary: mod+1..8 selects the nth tab, mod+9 the
   last one regardless of count *)
let select_workspace_index st i =
  let layout = Runtime.signal_get st.layout in
  let ids = List.map (fun (w : L.workspace) -> w.L.ws_id) layout.L.workspaces in
  let pick =
    if i = 8 then List.nth_opt ids (List.length ids - 1)
    else List.nth_opt ids i
  in
  match pick with
  | Some id -> switch_workspace st id
  | None -> ()

let close_active_workspace st =
  let layout = Runtime.signal_get st.layout in
  let w = L.active layout in
  if L.leaf_count layout > 1 then close_leaf st w.focus else
  match layout.L.workspaces with
  | [_] when Platform.desktop -> Cmdk_state.dispatch_id "window/close"
  | _ -> close_workspace st layout.L.active_ws

(* ---------- rename tracking ----------

   Tab titles resolve through the shared reference-metadata cache (see
   layout_view.payload_title). A page/block rename never mutates the
   layout tree and the debounced route reload can lag a broadcast by
   seconds, so without a trigger here nothing ever recomputed the tab
   strip: the label kept the title committed at navigation time. Bump
   the content generation when a broadcast touches an entity a leaf
   points at — the recompute then misses the invalidated cache,
   re-pulls it and lands the fresh title. *)

let payload_uuid (p : L.payload) =
  match p with
  | L.Page u | L.Anchored_page (u, _) | L.Block u | L.Pdf u ->
      if Wire.is_canonical_uuid_string u then Some u else None
  | _ -> None

let layout_uuids (layout : L.t) =
  let acc = ref [] in
  let collect (leaf : L.leaf) =
    match payload_uuid leaf.L.payload with
    | Some u -> acc := u :: !acc
    | None -> ()
  in
  List.iter
    (fun (w : L.workspace) ->
      List.iter collect (L.workspace_leaves w);
      List.iter (fun (f : L.floating) -> collect f.L.flo_leaf) w.L.floating)
    layout.L.workspaces;
  !acc

let entity_key_hit uuids key =
  match key with
  | Wire.Array [ Wire.Keyword "entity"; Wire.Uuid u ] -> List.mem u uuids
  | _ -> false

(* ---------- init ---------- *)

let init (ms : Model.t Signal.signal) : t =
  match !st_ref with
  (* the state is a process-wide singleton in production, but its signals
     belong to the mounting app's scheduler — a second app in the same
     process (test harnesses boot many) must re-create it or the reactive
     combinators mixing both schedulers throw *)
  | Some st when (match !model_signal with Some prev -> prev == ms | None -> false) -> st
  | _ ->
      let owner = Signal.signal_owner ms in
      let initial = L.empty () in
      let st =
        {
          layout = Signal.state owner initial;
          preview = Signal.state owner None;
          canvas_width = Signal.state owner (int_of_float (Ui_services.dom_viewport_width ()));
          canvas_height = Signal.state owner 0;
          gen = Signal.state owner 0;
          repo = None;
          last_synced_route = None;
          enabled = true;
          restore_pending = false;
          persisted_layout = initial;
        }
      in
      st_ref := Some st;
      model_signal := Some ms;
      Cmdk_state.nav_back_hook := (fun () -> nav_back st);
      Cmdk_state.nav_fwd_hook := (fun () -> nav_fwd st);
      Pdf_state.open_tab := (fun uuid -> open_in_new_workspace st (L.Pdf uuid));
      Cmdk_state.workspace_new_hook := (fun () -> new_workspace st);
      Cmdk_state.workspace_close_hook := (fun () -> close_active_workspace st);
      Cmdk_state.workspace_cycle_hook := (fun dir -> cycle_workspace st dir);
      Editor_state.focused_pane_scope := (fun () ->
        let layout = Runtime.signal_get st.layout in
        if L.tiled (L.active layout) then Some (editing_scope (main_leaf_id layout)) else None);
      Cmdk_state.pane_split_hook := (fun () -> pick_split st);
      Cmdk_state.pane_split_down_hook := (fun () ->
        split_down st (main_leaf_id (Runtime.signal_get st.layout)));
      Cmdk_state.workspace_index_hook := (fun i -> select_workspace_index st i);
      (* wheel scrolling itself is not a layout mutation, so reload would
         otherwise persist the stale offset from the most recent structural
         mutation. Capture the live scrollers synchronously while unloading. *)
      Ui_services.dom_on_window_event "pagehide" (fun _ -> capture_and_flush_scrolls st);
      Ui_services.dom_on_window_event "beforeunload" (fun _ -> capture_and_flush_scrolls st);
      (* follow graph switches: restore the per-graph layout document *)
      ignore
        (Signal.subscribe ~emit_initial:true ms (fun (m : Model.t) ->
             let enabled = Core_plugins.enabled Layout m in
             match m.Model.repo with
             | Some repo when st.repo <> Some repo || st.enabled <> enabled ->
                 workspace_epoch := Ui_services.env_random_uuid ();
                 let same_graph = st.repo = Some repo in
                 if st.enabled && same_graph then capture_and_flush_scrolls st;
                 st.enabled <- enabled;
                 (* Graph readiness precedes the first route commit. The
                    model can still show the outgoing graph's last page. *)
                 if enabled then begin
                   restore st repo;
                   if same_graph then follow_main_leaf st;
                   anchor_workspace st
                 end else begin
                   st.repo <- Some repo;
                   if not same_graph then st.persisted_layout <- L.empty ();
                   let layout = match payload_of_route m.route with
                     | Some page when same_graph -> L.of_page page
                     | _ -> L.empty () in
                   Runtime.signal_set st.layout layout
                 end;
                 st.last_synced_route <- Some m.Model.route
             | Some _ when st.last_synced_route <> Some m.route ->
                 sync_pane_from_route st m.route;
                 (* The incoming document has now replaced the boot screen. *)
                 let layout = Runtime.signal_get st.layout in
                 if is_split (L.active layout) then anchor_leaf st (main_leaf_id layout)
             | _ -> ()));
      (* rename broadcasts carry no layout mutation — recompute titles
         when a touched entity is one a leaf points at. [] means the
         keys are unknown, so refresh conservatively *)
      ignore
        (Runtime.on_sync (fun affected ->
           match !st_ref with
           | Some live when live == st ->
               let hit =
                 affected = []
                 || (match layout_uuids (Runtime.signal_get st.layout) with
                     | [] -> false
                     | uuids -> List.exists (entity_key_hit uuids) affected)
               in
               if hit then
                 Runtime.signal_set st.gen (Runtime.signal_get st.gen + 1)
           | _ -> ()));
      st

let ensure ms = init ms

let get () =
  match !st_ref with
  | Some st -> st
  | None -> failwith "layout_state used before init"

let persist_when_hidden ~scope st =
  Ui_services.dom_subscribe_document_event ~scope "visibilitychange" (fun _ ->
    if not (Ui_services.dom_document_visible ()) then begin
      capture_scrolls st;
      flush_persist st
    end)
