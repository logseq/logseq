(* Reactive layout state — the owner of the workspace tree.

   The pure model lives in Layout_model; this module applies mutations,
   loads pane content, and persists the layout document per graph in
   localStorage. Effects never live in the model.

   Pane content reuse: a leaf payload resolves to a Sidebar_state.item
   through the same loaders the right sidebar uses, and editing scopes
   register per pane — every pane is independently editable through the
   existing block-source machinery. *)

module L = Layout_model

let storage_key repo = "ls-layout-state-v2-" ^ repo

type t = {
  layout : L.t Signal.state;
  (* content generation: bumped when async item loads land, so views
     re-render even though the tree itself did not change *)
  gen : int Signal.state;
  mutable repo : string option;
  mutable last_synced_route : Model.route option;
  mutable restore_pending : bool;
}

let st_ref : t option ref = ref None
let model_signal : Model.t Signal.signal option ref = ref None

(* ---------- persistence ---------- *)

let persist_now st =
  match st.repo with
  | Some repo when st.restore_pending = false ->
      Ui_services.storage_set (storage_key repo)
        (L.serialize (Runtime.signal_get st.layout))
  | _ -> ()

(* mutations can arrive per-pointer-move (floating drags, divider
   resizes) — serializing the whole tree into localStorage on every one
   of them would dominate the gesture, so writes coalesce: the first
   mutation schedules the flush, later ones only dirty it *)
let persist_dirty = ref false
let persist_scheduled = ref false

let persist st =
  match st.repo with
  | Some _ when st.restore_pending = false ->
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
   Strip and floating panes can have focus outside the document tree. *)
let main_leaf_id layout =
  let w = L.active layout in
  let id = if w.zoomed <> 0 then w.zoomed else w.focus in
  let leaves = L.leaves w.root in
  if List.exists (fun (leaf : L.leaf) -> leaf.leaf_id = id) leaves
  then id else (List.hd leaves).leaf_id

let scroller_dom_id layout leaf_id =
  if leaf_id = main_leaf_id layout then "main-content-container"
  else Printf.sprintf "pscroll-%d" leaf_id

let capture_scrolls st =
  let layout = Runtime.signal_get st.layout in
  let read l leaf_id =
    match Ui_services.dom_by_id (scroller_dom_id l leaf_id) with
    | Some el when el.Ui_services.connected () ->
        let px = el.Ui_services.scroll_top () in
        L.set_scroll l leaf_id px
    | _ -> l
  in
  let w = L.active layout in
  let l1 = List.fold_left read layout (List.map (fun (lf : L.leaf) -> lf.L.leaf_id) (L.all_leaves layout)) in
  let l2 = List.fold_left read l1 (List.map (fun (lf : L.leaf) -> lf.L.leaf_id) layout.strip) in
  let l3 = List.fold_left read l2 (List.map (fun (f : L.floating) -> f.flo_leaf.L.leaf_id) w.L.floating) in
  if l3 != layout then Runtime.signal_set st.layout l3

let apply ?(save = persist) st (f : L.t -> L.t) =
  capture_scrolls st;
  let before = (L.active (Runtime.signal_get st.layout)).L.focus in
  Runtime.signal_set st.layout (f (Runtime.signal_get st.layout));
  save st;
  (* focus-follow: a newly focused strip card scrolls itself into view *)
  let layout = Runtime.signal_get st.layout in
  let now = (L.active layout).L.focus in
  if now <> before then
    match List.find_opt (fun (l : L.leaf) -> l.leaf_id = now) layout.strip with
    | Some leaf ->
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               match Ui_services.dom_by_id (Printf.sprintf "strip-pane-%d" leaf.leaf_id) with
               | Some el when el.Ui_services.connected () -> el.Ui_services.scroll_into_view_nearest ()
               | _ -> ())
             80)
    | None -> ()

let restore st repo =
  st.repo <- Some repo;
  st.restore_pending <- true;
  let layout =
    match Ui_services.storage_get (storage_key repo) with
    | Some text -> (
        match L.deserialize text with
        | Some l -> l
        | None -> L.empty ())
    | None -> L.empty ()
  in
  Runtime.signal_set st.layout layout;
  st.restore_pending <- false;
  persist st

let payload_of_route (r : Model.route) =
  match r with
  (* route page names are already decoded by Router.parse_path —
     decoding again breaks literal percent signs in page names *)
  | Model.Page name ->
      (match Ui_services.nav_hash_query_param "anchor" with
       | Some anchor -> Some (L.Anchored_page (name, anchor))
       | None -> Some (L.Page name))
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
  Option.map (fun (leaf : L.leaf) -> leaf.payload)
    (L.find_leaf_in layout (main_leaf_id layout))

(* When the tab already points at the requested destination the router
   is displaying an existing visit, e.g. after a tab switch or Back. *)
let shows st route =
  match payload_of_route route with
  | Some payload -> current_payload st = Some payload
  | None -> false

let pane_scope id = Printf.sprintf "pane-%d" id

let focused_split route =
  Option.bind !st_ref (fun st ->
    let layout = Runtime.signal_get st.layout in
    match (L.active layout).root with
    | L.Split _ when shows st route -> L.find_leaf_in layout (main_leaf_id layout)
    | _ -> None)

let owns_editor route =
  match focused_split route, Editor_state.editing () with
  | Some leaf, Some e when e.scope = "sidebar-" ^ pane_scope leaf.leaf_id ->
      Option.is_some (Editor_state.find_in (Editor_state.blocks_in_scope e.scope) e.uuid)
  | _ -> false

let sync_pane_from_route st route =
  st.last_synced_route <- Some route;
  match payload_of_route route with
  | Some payload when current_payload st <> Some payload ->
      apply ~save:flush_persist st (fun l -> L.navigate l (main_leaf_id l) payload)
  | _ -> ()

let nav_hash_of_payload payload =
  match payload with
  | L.Page name | L.Block name -> Some ("#/page/" ^ Ui_services.uri_encode_component name)
  | L.Anchored_page (name, anchor) ->
      Some ("#/page/" ^ Ui_services.uri_encode_component name ^
            "?anchor=" ^ Ui_services.uri_encode_component anchor)
  | L.Home -> Some "#/journals"
  | L.Plugin (id, _) -> Some ("#/plugin/" ^ Ui_services.uri_encode_component id)
  | L.File path -> Some ("#/file/" ^ Ui_services.uri_encode_component path)
  | L.Screen screen -> Some ("#/" ^ L.screen_path screen)
  | _ -> None

let current_hash ?(initial = false) st =
  Option.bind (current_payload st) (function
    | L.Home when initial -> None (* let the graph resolve its configured home *)
    | payload -> Option.map Runtime.nav_hash (nav_hash_of_payload payload))

(* Compare against the requested hash. A different tab may still be
   loading while the committed route already matches the incoming tab. *)
let follow_main_leaf st =
  Option.iter Ui_services.nav_set_hash (current_hash st)

let canonicalize_page st uuid =
  apply ~save:flush_persist st (fun l -> L.replace_payload l (main_leaf_id l) (L.Page uuid))

let discard_current st =
  apply ~save:flush_persist st (fun l -> L.discard_current l (main_leaf_id l));
  current_hash st

(* ---------- public mutations ---------- *)

let leaf_of_focus st = (L.active (Runtime.signal_get st.layout)).L.focus

(* write the leaf's model scroll offset into its live scroller once the
   content has had a chance to render — at navigate time the scroller is
   still empty, so retry on deferred beats until the offset sticks *)
let anchor_scroll st leaf_id px =
  let repo = st.repo in
  if px > 0.5 then
    let rec attempt n =
      if n > 0 then
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               let layout = Runtime.signal_get st.layout in
               if st.repo = repo && Option.exists (fun (leaf : L.leaf) -> leaf.scroll = px)
                    (L.find_leaf_in layout leaf_id) then
               match Ui_services.dom_by_id (scroller_dom_id layout leaf_id) with
               | Some el when el.Ui_services.connected () ->
                   el.Ui_services.set_scroll_top px;
                   if Float.abs (el.Ui_services.scroll_top () -. px) > 4. then attempt (n - 1)
               | _ -> attempt (n - 1))
             60)
    in
    attempt 12

let anchor_leaf st leaf_id =
  match L.find_leaf_in (Runtime.signal_get st.layout) leaf_id with
  | Some leaf -> anchor_scroll st leaf_id leaf.L.scroll
  | None -> ()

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

let go_back st leaf_id = before_leaf_navigation st leaf_id (fun () ->
  apply ~save:flush_persist st (fun l -> L.go_back l leaf_id);
  anchor_leaf st leaf_id;
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st)

let go_fwd st leaf_id = before_leaf_navigation st leaf_id (fun () ->
  apply ~save:flush_persist st (fun l -> L.go_fwd l leaf_id);
  anchor_leaf st leaf_id;
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st)

(* Capture the outgoing scroll positions before changing which leaf
   owns the router. Never persist an intermediate collapse ratio. *)
let restore_scrolls st =
  let layout = Runtime.signal_get st.layout in
  List.iter (fun (leaf : L.leaf) -> anchor_leaf st leaf.leaf_id) (L.all_leaves layout)

let focus_control selector =
  ignore (Ui_services.timers_timeout (fun () ->
    Option.iter (fun (el : Ui_services.el) -> el.focus ()) (Ui_services.dom_query selector)) 0)

let change_panes ?focus st change = before_navigation st (fun () ->
  apply ~save:flush_persist st change;
  follow_main_leaf st;
  restore_scrolls st;
  Option.iter focus_control focus)

let splittable (leaf : L.leaf) =
  match leaf.payload with
  | Page _ | Anchored_page _ | Home | Block _ -> true
  | _ -> false

let can_split (w : L.workspace) =
  Option.exists splittable (L.find_leaf w.focus w.root)

let open_split st leaf_id dir payload =
  change_panes st (fun l -> L.split_leaf l leaf_id dir payload)

let split_right ?leaf_id st =
  let w = L.active (Runtime.signal_get st.layout) in
  let id = Option.value leaf_id ~default:w.focus in
  match L.find_leaf id w.root with
  | Some leaf when splittable leaf && can_split w ->
      let repo = st.repo in
      let trigger = match leaf_id with
        | None -> "[data-workspace-id][aria-current=page]"
        | Some id -> Printf.sprintf "#pane-%d-split" id in
      Cmdk_state.pick_split ~trigger (fun () ->
        let current = L.active (Runtime.signal_get st.layout) in
        match L.find_leaf id current.root with
        | Some target when repo = st.repo && current.ws_id = w.ws_id &&
            current.focus = w.focus && can_split current && target.payload = leaf.payload ->
            open_split st id L.H leaf.payload;
            true
        | _ -> false)
  | _ -> ()

let join_workspace st id =
  let layout = Runtime.signal_get st.layout in
  if can_split (L.active layout) &&
     List.exists (fun (w : L.workspace) -> w.ws_id = id && can_split w) layout.workspaces
  then change_panes st (fun l -> L.join_workspace l id)

let separate_workspace st id =
  if (Runtime.signal_get st.layout).active_ws = id then
    change_panes st (fun l -> L.separate_workspace l id)
  else apply ~save:flush_persist st (fun l -> L.separate_workspace l id)

let divider =
  if Platform.desktop then "#workspace-divider"
  else ".ls-workspace-split > .lui-split-divider"

let minimize_leaf st id =
  change_panes ~focus:".ls-pane [id$='-restore']" st (fun l -> L.minimize_leaf l id)

let restore_split st =
  change_panes ~focus:divider st L.restore_split

let swap_panes st = change_panes st L.swap_panes

let close_leaf st leaf_id =
  if L.leaf_count (Runtime.signal_get st.layout) > 1 then
    change_panes ~focus:"#main-content-container" st (fun l -> L.close_leaf_real l leaf_id)

(* ⇧click target: the right strip — a dock-owned column of content-sized
   panes outside the split tree *)
let open_in_strip st payload =
  apply st (fun l -> L.open_in_strip l payload)

let close_strip_leaf st leaf_id =
  apply st (fun l -> L.close_strip_leaf l leaf_id);
  (* cljs rule: the right dock closes itself once its last item goes away —
     the strip is the dock's content model in the tiling layout *)
  let layout = Runtime.signal_get st.layout in
  if layout.L.strip = [] && (Runtime.model ()).Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar

let strip_has_panes st =
  let layout = Runtime.signal_get st.layout in
  layout.L.strip <> []

let reveal_pane id =
  Option.iter (fun (el : Ui_services.el) -> el.scroll_into_view_nearest ())
    (Ui_services.dom_by_id (Printf.sprintf "leaf-%d" id))

let focus st leaf_id =
  let layout = Runtime.signal_get st.layout in
  if main_leaf_id layout <> leaf_id then begin
    change_panes st (fun l -> L.focus_leaf l leaf_id);
    if L.leaf_count layout > 2 then reveal_pane leaf_id
  end

let set_ratio st split_id ratio =
  Runtime.signal_set st.layout (L.set_ratio (Runtime.signal_get st.layout) split_id ratio);
  persist st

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

let toggle_zoom st leaf_id = apply st (fun l -> L.toggle_zoom l leaf_id)

(* Header history follows the pane that owns the route. *)
let can_back layout = L.can_back layout (main_leaf_id layout)
let can_fwd layout = L.can_fwd layout (main_leaf_id layout)

let nav_back st =
  let layout = Runtime.signal_get st.layout in
  let mid = main_leaf_id layout in
  if L.can_back layout mid then go_back st mid

let nav_fwd st =
  let layout = Runtime.signal_get st.layout in
  let mid = main_leaf_id layout in
  if L.can_fwd layout mid then go_fwd st mid

(* ---------- workspaces ---------- *)

let open_in_new_workspace st payload = before_navigation st (fun () ->
  apply ~save:flush_persist st (fun l -> L.open_workspace l payload);
  follow_main_leaf st)

let new_workspace st = before_navigation st (fun () -> apply ~save:flush_persist st L.new_workspace)

let switch_workspace st ws_id =
  change_panes st (fun l -> L.switch_workspace l ws_id)

let close_workspace st ws_id =
  let active = (Runtime.signal_get st.layout).active_ws in
  let close () =
    apply ~save:flush_persist st (fun l -> L.close_workspace l ws_id);
    if active <> (Runtime.signal_get st.layout).active_ws then follow_main_leaf st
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
  match layout.L.workspaces with
  | [_] when Platform.desktop -> Cmdk_state.dispatch_id "window/close"
  | _ -> close_workspace st layout.L.active_ws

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
      let st =
        {
          layout = Signal.state owner (L.empty ());
          gen = Signal.state owner 0;
          repo = None;
          last_synced_route = None;
          restore_pending = false;
        }
      in
      st_ref := Some st;
      model_signal := Some ms;
      Cmdk_state.nav_back_hook := (fun () -> nav_back st);
      Cmdk_state.nav_fwd_hook := (fun () -> nav_fwd st);
      Cmdk_state.workspace_new_hook := (fun () -> new_workspace st);
      Cmdk_state.workspace_close_hook := (fun () -> close_active_workspace st);
      Cmdk_state.workspace_cycle_hook := (fun dir -> cycle_workspace st dir);
      Cmdk_state.workspace_index_hook := (fun i -> select_workspace_index st i);
      (* follow graph switches: restore the per-graph layout document *)
      ignore
        (Signal.subscribe ~emit_initial:true ms (fun (m : Model.t) ->
             match m.Model.repo with
             | Some repo when st.repo <> Some repo ->
                 (* Graph readiness precedes the first route commit. The
                    model can still show the outgoing graph's last page. *)
                 restore st repo;
                 st.last_synced_route <- Some m.Model.route
             | Some _ when st.last_synced_route <> Some m.route ->
                 sync_pane_from_route st m.route;
                 (* The incoming document has now replaced the boot screen. *)
                 let layout = Runtime.signal_get st.layout in
                 if L.leaf_count layout > 1 then anchor_leaf st (main_leaf_id layout)
             | _ -> ()));
      st

let ensure ms = init ms

let get () =
  match !st_ref with
  | Some st -> st
  | None -> failwith "layout_state used before init"

let switch_pane st =
  let l = Runtime.signal_get st.layout in
  match List.find_opt (fun (leaf : L.leaf) -> leaf.leaf_id <> main_leaf_id l) (L.all_leaves l) with
  | Some leaf ->
      change_panes ~focus:".ls-pane [id$='-switch']" st (fun l -> L.focus_leaf l leaf.leaf_id)
  | None -> ()

(* The web split host creates its own separator. *)
let identify_divider st =
  match (L.active (Runtime.signal_get st.layout)).root, Ui_services.dom_query divider with
  | L.Split { a = Leaf primary; _ }, Some el ->
      el.set_attr "aria-controls" (Printf.sprintf "leaf-%d" primary.leaf_id)
  | _ -> ()

let bind_split_events ~scope st =
  Ui_services.dom_subscribe_document_event ~scope "visibilitychange" (fun _ ->
    if not (Ui_services.dom_document_visible ()) then begin
      capture_scrolls st;
      flush_persist st
    end);
  let on_divider (event : Ui_services.ev) action =
    match Option.bind event.target (fun target -> target.closest divider),
          (L.active (Runtime.signal_get st.layout)).root with
    | Some _, L.Split { a = Leaf primary; b = Leaf _; split_id; _ } ->
        event.prevent_default ();
        event.stop_propagation ();
        action primary.leaf_id split_id
    | _ -> () in
  if not Platform.desktop then
    Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown" (fun event ->
      if event.key = Some "Enter" && not event.repeat then
        on_divider event (fun id _ -> minimize_leaf st id));
  Ui_services.dom_subscribe_document_event ~scope "dblclick" (fun event ->
    on_divider event (fun _ split_id -> set_ratio st split_id 0.5))
